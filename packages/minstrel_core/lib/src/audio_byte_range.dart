import 'dart:io';

/// Inclusive byte offsets advertised by a server for a resumable response.
class AudioByteRange {
  final int start;
  final int end;
  final int? total;

  const AudioByteRange._(this.start, this.end, this.total);

  static final _pattern = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$');

  static AudioByteRange? parse(String? header, int? length) {
    final m = _pattern.firstMatch(header ?? '');
    if (m == null) return null;
    final start = int.tryParse(m[1]!);
    final end = int.tryParse(m[2]!);
    final total = int.tryParse(m[3]!);
    if (start == null || end == null || end < start || (m[3] != '*' && total == null) ||
        (total != null && end >= total) || (length != null && length >= 0 && length != end - start + 1)) {
      return null;
    }
    return AudioByteRange._(start, end, total);
  }

  static AudioByteRange? of(HttpClientResponse response) {
    final headers = response.headers;
    if (response.statusCode == HttpStatus.partialContent) {
      return parse(headers.value(HttpHeaders.contentRangeHeader), response.contentLength);
    }
    final ranges = headers.value(HttpHeaders.acceptRangesHeader)?.toLowerCase() ?? '';
    if (response.statusCode == HttpStatus.ok && ranges.contains('bytes') && response.contentLength > 0) {
      return AudioByteRange._(0, response.contentLength - 1, response.contentLength);
    }
    return null;
  }
}
