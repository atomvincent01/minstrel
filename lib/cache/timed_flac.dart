part of 'progressive_download.dart';

/// One writer appends independent time responses. The index puts their
/// frames in playback order without retaining the audio in memory.
class TimedFlac {
  final ProgressiveDownload _download;
  final Duration duration;
  final File _file;
  final _frames = SplayTreeMap<int, ({int offset, int length, int number, int samples})>();
  FlacHeader? _header;
  int _next = 0;
  int? _stop;

  TimedFlac._(this._download, this.duration) : _file = _download.file;

  PartialTrack get _part => _download.part;
  static const _block = Duration(milliseconds: 100);
  int get _expected => (duration.inMicroseconds - 1) ~/ _block.inMicroseconds + 1;
  int get _count {
    final samples = _part.timeSamples;
    return samples == null || _header == null ? _expected : (samples - 1) ~/ _header!.blockSize + 1;
  }

  bool get _complete => _part.timeSamples != null && _frames.length == _count;
  int _index(Duration position) => (position.inMicroseconds ~/ _block.inMicroseconds).clamp(0, _count - 1);
  Duration offset(Duration position) => _block * _index(position);

  void _prioritize(Duration position) {
    final at = _index(position);
    if (_download._finished || _frames.containsKey(at) || _next == at || _download._seek == at) return;
    _download._redirect(at);
  }

  String _request() {
    var at = _index(_download._target);
    while (_frames.containsKey(at)) {
      at++;
    }
    if (at >= _count) {
      at = 0;
      while (_frames.containsKey(at)) {
        at++;
      }
    }
    if (at >= _count) throw const FormatException('Missing end of FLAC stream');
    _next = at;
    final stop = _stop = _frames.firstKeyAfter(at);
    return formatTimeSeekRange(_block * at, stop == null ? null : _block * stop);
  }

  bool _accept(HttpClientResponse response) {
    final headers = response.headers;
    final range = parseTimeSeekRange(headers.value(HomeProxy.timeSeekHeader));
    final version = headers.value(HttpHeaders.lastModifiedHeader);
    if (response.statusCode != HttpStatus.ok && response.statusCode != HttpStatus.partialContent) return false;
    if (_part.timeVersion != null && version != _part.timeVersion) {
      _download.changed = true;
      return false;
    }
    if (version == null || version.isEmpty || headers.value('x-minstrel-transcoded') != null ||
        normalizeMime(headers.contentType?.mimeType ?? '') != 'audio/flac' ||
        range == null || range.start != _block * _next || range.total != duration ||
        range.end != (_stop == null ? duration : _block * _stop!)) {
      return false;
    }
    _part.timeVersion = version;
    _part.mimeType = 'audio/flac';
    return true;
  }

  void _validate(int at, FlacFrame frame) {
    final h = frame.header;
    if (h.blockSize * 10 != h.sampleRate || (_header != null && !_header!.compatibleWith(h)) ||
        at > _expected || _frames.containsKey(at) || (_frames[at - 1]?.samples ?? h.blockSize) != h.blockSize ||
        (frame.samples < h.blockSize && _frames.firstKeyAfter(at) != null)) {
      throw const FormatException('Incompatible FLAC time slice');
    }
    _header ??= h;
  }

  void _record(int at, FlacFrame frame, int offset) {
    _frames[at] = (offset: offset, length: frame.bytes.length, number: frame.number, samples: frame.samples);
  }

  // The advertised duration may be a video container's clock. Preserve
  // the exact audio length, but never accept a missing section as EOF.
  void _end(int samples) {
    final rate = _header!.sampleRate;
    if ((samples * Duration.microsecondsPerSecond - duration.inMicroseconds * rate).abs() >
        _block.inMicroseconds * rate) {
      throw const FormatException('FLAC duration mismatch');
    }
    _part.timeSamples = samples;
  }

  Future<void> _restore(RandomAccessFile writer) async {
    final slices = _part.timeSlices;
    if (slices == null) return;
    if (_part.timeVersion == null || _part.bytes != await writer.length() || _part.bytes > _download.limit) {
      throw const FormatException('Invalid partial FLAC stream');
    }
    for (var i = 0; i < slices.length; i++) {
      final (first, start) = slices[i];
      final end = slices.elementAtOrNull(i + 1)?.$2 ?? _part.bytes;
      await for (final frame in scanFlac(_file.openRead(start, end))) {
        if (_download.cancelled) return;
        final at = first + frame.number;
        _validate(at, frame);
        _record(at, frame, start + frame.offset);
      }
    }
    if (_part.timeSamples case final samples?) {
      final last = _frames.lastKey()!;
      if (samples != last * _header!.blockSize + _frames[last]!.samples) {
        throw const FormatException('Invalid saved FLAC length');
      }
      _end(samples);
    }
    if (!_download._ready.isCompleted) _download._ready.complete(true);
  }

  bool get _interrupted => _download.cancelled || _download.suspended || _download._seek != null;

  Future<void> _receive(HttpClientResponse response, RandomAccessFile writer,
      Future<void> Function(PartialTrack)? remember) async {
    final start = _next;
    final stop = _stop;
    // Hold at most the last two frames until a clean EOF confirms the
    // track length. An interrupted tail can then resume at its first gap.
    final tail = <FlacFrame>[];
    await for (final frame in scanFlac(response.timeout(_download.timeout))) {
      if (_interrupted) return;
      final at = start + frame.number;
      _validate(at, frame);
      if (stop != null && (at >= stop || frame.samples != frame.header.blockSize)) {
        throw const FormatException('Invalid FLAC gap response');
      }
      if (stop == null && at >= _expected - 1) {
        tail.add(frame);
      } else {
        await _append(frame, writer, remember);
        if (_interrupted) return;
      }
    }
    if (_interrupted) return;
    if (stop != null) {
      if (_next < stop) throw const HttpException('Interrupted FLAC gap');
      return;
    }
    if (_next + tail.length < _expected - 1) throw const HttpException('Interrupted FLAC stream');
    final samples = (_next + tail.length - 1) * _header!.blockSize +
        (tail.isEmpty ? _frames[_next - 1]!.samples : tail.last.samples);
    _end(samples);
    for (final frame in tail) {
      await _append(frame, writer, remember);
    }
    await remember?.call(_part);
    _download._wake();
  }

  Future<void> _append(FlacFrame frame, RandomAccessFile writer,
      Future<void> Function(PartialTrack)? remember) async {
    final start = _part.extent;
    final first = frame.number == 0;
    final data = first ? [...flacWithTotalSamples(frame.header.bytes, 0), ...frame.bytes] : frame.bytes;
    if (!await _download._store(writer, data)) throw const FormatException('FLAC exceeds cache budget');
    if (first) {
      (_part.timeSlices ??= []).add((_next, start));
      await remember?.call(_part);
    }
    _record(_next++, frame, _part.extent - frame.bytes.length);
    if (!_download._ready.isCompleted) _download._ready.complete(true);
    _download._wake();
  }

  Stream<List<int>> read(Duration position) {
    final at = _index(position);
    if (!_frames.containsKey(at)) _download.prioritize(position);
    final samples = _part.timeSamples;
    return joinFlac(_readFrames(at), totalSamples: samples == null ? null : samples - at * _header!.blockSize);
  }

  Stream<FlacFrame> _readFrames(int at) async* {
    // Adoption replaces the append-only file with a canonical stream.
    // Open readers keep their descriptor. Later readers use the new file.
    RandomAccessFile reader;
    try {
      reader = await _file.open();
    } on PathNotFoundException {
      if (_download.file == _file) rethrow;
      yield* scanFlac(_download.file.openRead()).skip(at);
      return;
    }
    try {
      while (_part.timeSamples == null || at < _count) {
        final frame = _frames[at];
        if (frame == null) {
          _download._checkRead();
          if (_download.cancelled) return;
          if (_download._finished) throw const HttpException('Interrupted FLAC read');
          await (_download._changed ??= Completer<void>()).future;
          continue;
        }
        await reader.setPosition(frame.offset);
        yield FlacFrame.fromBytes(_header!, frame.number, await reader.read(frame.length));
        at++;
      }
    } finally {
      await reader.close();
    }
  }

  Future<void> assemble(File output) async {
    final sink = output.openWrite();
    try {
      await sink.addStream(read(Duration.zero));
    } finally {
      await sink.close();
    }
  }
}
