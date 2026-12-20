import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

// Native FLAC, RFC 9639 sections 8 and 9. FFmpeg starts a fresh, fixed-block
// stream for every time request. Only the frame numbers and CRCs need rewriting.
const _maxSamples = 0xfffffffff;
const _streamInfoEnd = 42;

class FlacHeader {
  final Uint8List bytes;
  final int blockSize;
  final int sampleRate;
  final int channels;
  final int bitsPerSample;
  final int totalSamples;

  int get firstFrameOffset => bytes.length;
  Uint8List get streamInfo => Uint8List.sublistView(bytes, 8, _streamInfoEnd);

  bool compatibleWith(FlacHeader other) =>
      sampleRate == other.sampleRate && blockSize == other.blockSize &&
      channels == other.channels && bitsPerSample == other.bitsPerSample;

  FlacHeader._(this.bytes, ByteData data)
      : blockSize = data.getUint16(8),
        sampleRate = data.getUint32(18) >> 12,
        channels = ((bytes[20] >> 1) & 7) + 1,
        bitsPerSample = ((data.getUint16(20) >> 4) & 31) + 1,
        totalSamples = ((bytes[21] & 15) << 32) | data.getUint32(22) {
    if (blockSize < 16 || data.getUint16(10) != blockSize || sampleRate == 0 || bitsPerSample < 4) {
      throw const FormatException('Expected fixed-block FLAC audio');
    }
  }
}

/// Produce the 42-byte header for a joined stream. Seek tables, frame sizes
/// and MD5 belong to the individual chunk. Zero means unknown in STREAMINFO.
Uint8List flacWithTotalSamples(Uint8List header, int totalSamples) {
  if (totalSamples < 0 || totalSamples > _maxSamples || header.length < _streamInfoEnd) {
    throw const FormatException('Invalid FLAC stream length');
  }
  final result = header.sublist(0, _streamInfoEnd);
  result[4] = 0x80;
  result.fillRange(12, 18, 0);
  result[21] = (result[21] & 0xf0) | (totalSamples >> 32);
  ByteData.sublistView(result).setUint32(22, totalSamples & 0xffffffff);
  result.fillRange(26, _streamInfoEnd, 0);
  return result;
}

class FlacFrame {
  final FlacHeader header;
  final int offset;
  final int number;
  final int samples;
  final Uint8List bytes;
  final int _crcOffset;

  int get startSample => number * header.blockSize;
  Duration get position => Duration(microseconds: startSample * Duration.microsecondsPerSecond ~/ header.sampleRate);

  FlacFrame._(this.header, this.offset, this.number, this.samples, this.bytes, this._crcOffset);

  /// Validate a single indexed frame from the cache, using its original
  /// number in the independent FLAC response that supplied it.
  factory FlacFrame.fromBytes(FlacHeader header, int number, Uint8List bytes) {
    try {
      final (samples, crcOffset, length) = _frameLayout(bytes, header, number);
      if (length != bytes.length) throw const FormatException('Extra data after FLAC frame');
      return FlacFrame._(header, 0, number, samples, bytes, crcOffset);
    } on RangeError {
      throw const FormatException('Truncated cached FLAC frame');
    }
  }

  /// Keep the encoded subframes intact when moving this frame to [next].
  Uint8List renumber(int next) {
    if (number == next) return bytes;
    final encoded = _frameNumber(next);
    final oldSize = _frameNumber(number).length;
    final delta = encoded.length - oldSize;
    final out = Uint8List(bytes.length + delta)
      ..setRange(0, 4, bytes)
      ..setRange(4, 4 + encoded.length, encoded);
    out.setRange(4 + encoded.length, out.length, bytes, 4 + oldSize);
    out[_crcOffset + delta] = _crc(out, _crcOffset + delta, header: true);
    ByteData.sublistView(out).setUint16(out.length - 2, _crc(out, out.length - 2));
    return out;
  }
}

/// Read only the metadata, cancelling the input once it is available.
Future<FlacHeader> readFlacHeader(Stream<List<int>> input) async {
  final reader = _FlacInput(input);
  try {
    return await reader.header();
  } finally {
    await reader.source.cancel();
  }
}

/// Scan one standalone stream. Frame bytes include both CRCs. Offsets and
/// sample positions are relative to the beginning of this chunk.
Stream<FlacFrame> scanFlac(Stream<List<int>> input, {void Function(FlacHeader)? onHeader}) async* {
  final reader = _FlacInput(input);
  try {
    final header = await reader.header();
    onHeader?.call(header);
    var number = 0;
    var samples = 0;
    while (await reader.fill(1)) {
      if (samples != number * header.blockSize) throw const FormatException('Short interior FLAC frame');
      final frame = await reader.frame(header, number++);
      samples += frame.samples;
      if (samples > _maxSamples || (header.totalSamples != 0 && samples > header.totalSamples)) {
        throw const FormatException('Too many FLAC samples');
      }
      yield frame;
    }
    if (samples == 0 || (header.totalSamples != 0 && samples != header.totalSamples)) {
      throw const FormatException('Incomplete FLAC stream');
    }
  } finally {
    await reader.source.cancel();
  }
}

/// Remux the requested frames in playback order. The cache supplies their
/// order across independent responses, each with its own frame numbering.
/// Only the last frame can be short. [totalSamples] counts output samples.
Stream<List<int>> joinFlac(Stream<FlacFrame> frames, {int? totalSamples}) async* {
  FlacHeader? original;
  var written = 0;
  var number = 0;
  await for (final frame in frames) {
    original ??= frame.header;
    if (!original.compatibleWith(frame.header)) throw const FormatException('FLAC format changed between chunks');
    if (written != number * original.blockSize) throw const FormatException('Short interior FLAC frame');
    written += frame.samples;
    if (written > (totalSamples ?? _maxSamples)) throw const FormatException('Oversized joined FLAC stream');
    if (number == 0) yield flacWithTotalSamples(original.bytes, totalSamples ?? 0);
    yield frame.renumber(number++);
  }
  if (written == 0 || (totalSamples != null && totalSamples != written)) {
    throw const FormatException('Incomplete joined FLAC stream');
  }
}

// Keep only the unread input and one bounded metadata section or frame.
// Geometric refill avoids rescanning a partial frame for every network byte.
class _FlacInput {
  static const _limit = 1 << 24;
  final StreamIterator<List<int>> source;
  Uint8List _data = Uint8List(65536);
  int _start = 0, _end = 0, _offset = 0;
  List<int> _part = const [];
  int _consumed = 0;
  bool _done = false;

  _FlacInput(Stream<List<int>> input) : source = StreamIterator(input);

  Future<bool> fill(int count) async {
    if (count > _limit) throw const FormatException('FLAC metadata or frame too large');
    while (_end - _start < count && !_done) {
      if (_consumed == _part.length) {
        if (!await source.moveNext()) {
          _done = true;
          break;
        }
        _part = source.current;
        _consumed = 0;
      }
      if (_end == _data.length) {
        final next = count <= _data.length ? _data : Uint8List(min(_limit, max(count, _data.length * 2)));
        next.setRange(0, _end - _start, _data, _start);
        _data = next;
        _end -= _start;
        _start = 0;
      }
      final n = min(_data.length - _end, _part.length - _consumed);
      _data.setRange(_end, _end + n, _part, _consumed);
      _consumed += n;
      _end += n;
    }
    return _end - _start >= count;
  }

  Uint8List _take(int count) {
    final bytes = _data.sublist(_start, _start + count);
    _start += count;
    _offset += count;
    return bytes;
  }

  Future<FlacHeader> header() async {
    if (!await fill(_streamInfoEnd) || ByteData.sublistView(_data).getUint32(0) != 0x664c6143) {
      throw const FormatException('Missing FLAC marker or STREAMINFO');
    }
    var pos = 4;
    while (await fill(pos + 4)) {
      final type = _data[pos] & 0x7f;
      final last = _data[pos] >= 128;
      final length = ByteData.sublistView(_data).getUint32(pos) & 0xffffff;
      if ((pos == 4 ? type != 0 || length != 34 : type == 0) || type == 127) {
        throw const FormatException('Invalid FLAC metadata');
      }
      pos += 4 + length;
      if (!await fill(pos)) break;
      if (last) {
        final bytes = _take(pos);
        return FlacHeader._(bytes, ByteData.sublistView(bytes));
      }
    }
    throw const FormatException('Truncated FLAC metadata');
  }

  Future<FlacFrame> frame(FlacHeader header, int number) async {
    var checked = 0;
    var crc = 0;
    while (true) {
      final bytes = Uint8List.sublistView(_data, _start, _end);
      try {
        final (samples, crcOffset, length) = _frameLayout(bytes, header, number);
        return FlacFrame._(header, _offset, number, samples, _take(length), crcOffset);
      } on RangeError {
        // The layout reader indexes the available prefix, never the slack
        // space at the end of the buffer. A complete frame (including its
        // footer) has CRC16 zero. Retry immediately on that hint so a growing
        // file never has to provide the next frame before playback starts.
        if (_done || bytes.length >= _limit) throw const FormatException('Truncated or oversized FLAC frame');
        final target = min(_limit, max(64, bytes.length * 2));
        while (await fill(_end - _start + 1) && _end - _start < target) {
          var possibleEnd = false;
          while (checked < _end - _start) {
            crc = _crc16Byte(crc, _data[_start + checked++]);
            if (crc == 0 && checked >= 10) possibleEnd = true;
          }
          if (possibleEnd) break;
        }
      }
    }
  }
}

// A fixed-block number is an extended UTF-8 integer (up to 31 bits).
// Comparing the expected encoding also rejects non-canonical input.
Uint8List _frameNumber(int number) {
  if (number < 0 || number > 0x7fffffff) throw const FormatException('Invalid FLAC frame number');
  if (number < 128) return Uint8List.fromList([number]);
  final size = (number.bitLength + 3) ~/ 5;
  final bytes = Uint8List(size);
  for (var i = size - 1; i > 0; i--) {
    bytes[i] = 0x80 | (number & 63);
    number >>= 6;
  }
  bytes[0] = (0xff << (8 - size)) | number;
  return bytes;
}

const _rates = [0, 88200, 176400, 192000, 8000, 16000, 22050, 24000, 32000, 44100, 48000, 96000];
const _depths = [0, 8, 12, 0, 16, 20, 24, 32];

(int, int, int) _frameLayout(Uint8List bytes, FlacHeader header, int number) {
  final data = ByteData.sublistView(bytes);
  if (data.getUint16(0) != 0xfff8 || bytes[3].isOdd) throw const FormatException('Invalid fixed FLAC frame');
  var p = 4;
  for (final octet in _frameNumber(number)) {
    if (bytes[p++] != octet) throw const FormatException('Out-of-order FLAC frame');
  }
  int word() {
    final value = data.getUint16(p);
    p += 2;
    return value;
  }

  final block = bytes[2] >> 4;
  final samples = switch (block) {
    0 => throw const FormatException('Reserved FLAC block size'),
    1 => 192,
    <= 5 => 144 << block,
    6 => bytes[p++] + 1,
    7 => word() + 1,
    _ => 256 << (block - 8),
  };
  final rateCode = bytes[2] & 15;
  final rate = switch (rateCode) {
    0 => header.sampleRate,
    12 => bytes[p++] * 1000,
    13 => word(),
    14 => word() * 10,
    15 => throw const FormatException('Reserved FLAC sample rate'),
    _ => _rates[rateCode],
  };
  final layout = bytes[3] >> 4;
  final depth = (bytes[3] >> 1) & 7;
  if (samples > header.blockSize || rate != header.sampleRate || layout > 10 ||
      (layout < 8 ? layout + 1 : 2) != header.channels ||
      (depth != 0 && _depths[depth] != header.bitsPerSample)) {
    throw const FormatException('FLAC frame disagrees with STREAMINFO');
  }
  if (bytes[p] != _crc(bytes, p, header: true)) throw const FormatException('Invalid FLAC frame header CRC');
  final bits = _Bits(bytes, (p + 1) * 8);
  for (var channel = 0; channel < header.channels; channel++) {
    final side = layout >= 8 && channel == (layout == 9 ? 0 : 1);
    bits.subframe(samples, header.bitsPerSample + (side ? 1 : 0));
  }
  final padding = -bits.position & 7;
  if (padding != 0 && bits.read(padding) != 0) throw const FormatException('Invalid FLAC frame padding');
  final end = bits.position >> 3;
  if (data.getUint16(end) != _crc(bytes, end)) throw const FormatException('Invalid FLAC frame CRC');
  return (samples, p, end + 2);
}

// Walk the subframe syntax to locate the footer exactly. A sync pattern
// inside verbatim audio or a residual must never masquerade as a boundary.
class _Bits {
  final Uint8List bytes;
  int position;

  _Bits(this.bytes, this.position);

  int read(int count) {
    final i = position >> 3;
    final left = 8 - (position & 7);
    var value = bytes[i];
    if (count > left) value = (value << 8) | bytes[i + 1];
    position += count;
    return (value >> ((left - count) & 7)) & ((1 << count) - 1);
  }

  int _unary() {
    final start = position;
    var value = bytes[position >> 3] & (0xff >> (position & 7));
    while (value == 0) {
      position = (position | 7) + 1;
      value = bytes[position >> 3];
    }
    position = (position & ~7) + 9 - value.bitLength;
    return position - start - 1;
  }

  void subframe(int samples, int depth) {
    if (read(1) != 0) throw const FormatException('Invalid FLAC subframe');
    final type = read(6);
    if (read(1) != 0) depth -= _unary() + 1;
    if (depth <= 0) throw const FormatException('Invalid FLAC wasted bits');
    if (type <= 1) {
      position += depth * (type == 0 ? 1 : samples);
      return;
    }
    final order = switch (type) {
      >= 8 && <= 12 => type - 8,
      >= 32 => type - 31,
      _ => throw const FormatException('Reserved FLAC predictor'),
    };
    position += depth * order;
    if (type >= 32) {
      final precision = read(4) + 1;
      if (precision == 16 || read(5) >= 16) throw const FormatException('Invalid FLAC predictor');
      position += precision * order;
    }
    final width = read(2) + 4;
    final partitions = 1 << read(4);
    final size = samples ~/ partitions;
    if (width > 5 || size <= order || samples % partitions != 0) {
      throw const FormatException('Invalid FLAC residual partitions');
    }
    for (var i = 0; i < partitions; i++) {
      final count = i == 0 ? size - order : size;
      final rice = read(width);
      if (rice == (1 << width) - 1) {
        final raw = read(5);
        position += raw * count;
      } else {
        for (var j = 0; j < count; j++) {
          _unary();
          position += rice;
        }
      }
    }
  }
}

List<int> _crcTable(int width, int polynomial) => List<int>.generate(256, (byte) {
  var crc = byte << (width - 8);
  for (var bit = 0; bit < 8; bit++) {
    crc = (crc << 1) ^ ((crc & (1 << (width - 1))) == 0 ? 0 : polynomial);
  }
  return crc & ((1 << width) - 1);
});

final _crc8 = _crcTable(8, 0x07);
final _crc16 = _crcTable(16, 0x8005);

int _crc16Byte(int crc, int value) => ((crc << 8) & 0xffff) ^ _crc16[(crc >> 8) ^ value];

int _crc(Uint8List bytes, int end, {bool header = false}) {
  var crc = 0;
  for (var i = 0; i < end; i++) {
    crc = header ? _crc8[crc ^ bytes[i]] : _crc16Byte(crc, bytes[i]);
  }
  return crc;
}
