import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Read only FLAC metadata. Skip artwork and padding by offset, even when
/// the server puts them before the Vorbis comments.
Future<String?> flacDescription(Uri uri) async {
  final client = HttpClient()..autoUncompress = false;
  try {
    return await _readMetadata(client, uri).timeout(const Duration(seconds: 8));
  } on IOException {
    return null;
  } on TimeoutException {
    return null;
  } on FormatException {
    return null;
  } finally {
    client.close(force: true);
  }
}

Future<String?> _readMetadata(HttpClient client, Uri uri) async {
  var base = 0;
  var buffer = Uint8List(0);
  var requests = 0;
  Future<Uint8List> read(int offset, int length) async {
    if (offset < base || offset + length > base + buffer.length) {
      if (++requests > 12) throw const FormatException('Too many FLAC ranges');
      final count = length < 4096 ? 4096 : length;
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-${offset + count - 1}');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final response = await request.close();
      final range = response.headers.value(HttpHeaders.contentRangeHeader);
      if (response.statusCode != HttpStatus.partialContent ||
          range == null || !range.startsWith('bytes $offset-') || response.contentLength > count) {
        throw const FormatException('FLAC range unavailable');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (bytes.length + chunk.length > count) throw const FormatException('Oversized FLAC range');
        bytes.add(chunk);
      }
      if (bytes.length < length) throw const FormatException('Short FLAC range');
      base = offset;
      buffer = bytes.takeBytes();
    }
    return Uint8List.sublistView(buffer, offset - base, offset - base + length);
  }

  if (ascii.decode(await read(0, 4)) != 'fLaC') return null;
  var offset = 4;
  while (true) {
    final header = await read(offset, 4);
    offset += 4;
    final size = (header[1] << 16) | (header[2] << 8) | header[3];
    if ((header[0] & 0x7f) == 4) {
      if (size > 1024 * 1024) return null;
      return _description(await read(offset, size));
    }
    if ((header[0] & 0x80) != 0) return null;
    offset += size;
  }
}

String? _description(Uint8List block) {
  final data = ByteData.sublistView(block);
  var pos = 0;
  int length() {
    if (pos + 4 > block.length) throw const FormatException('Missing comment length');
    final n = data.getUint32(pos, Endian.little);
    pos += 4;
    return n;
  }

  Uint8List field() {
    final n = length();
    if (pos + n > block.length) throw const FormatException('Short comment field');
    final start = pos;
    pos += n;
    return Uint8List.sublistView(block, start, pos);
  }

  field(); // Vendor.
  final count = length();
  final descriptions = <String>{};
  final comments = <String>{};
  for (var i = 0; i < count; i++) {
    final entry = field();
    final equals = entry.indexOf(0x3d); // '='
    if (equals != 'DESCRIPTION'.length && equals != 'COMMENT'.length) continue;
    final key = ascii.decode(entry.sublist(0, equals), allowInvalid: true).toUpperCase();
    if (key != 'DESCRIPTION' && key != 'COMMENT') continue;
    final text = utf8.decode(entry.sublist(equals + 1), allowMalformed: true).trim();
    if (text.isNotEmpty) (key == 'DESCRIPTION' ? descriptions : comments).add(text);
  }
  final values = descriptions.isEmpty ? comments : descriptions;
  return values.isEmpty ? null : values.join('\n\n');
}
