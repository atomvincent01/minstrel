/// Parses UPnP time strings such as `0:04:23.974`, `01:02:03` or `263.9`.
/// Returns null for empty, `NOT_IMPLEMENTED` and other unparseable values.
Duration? parseUpnpDuration(String? s) {
  if (s == null) return null;
  s = s.trim();
  if (s.isEmpty) return null;
  final parts = s.split(':');
  if (parts.length > 3) return null;
  var seconds = 0.0;
  for (final p in parts) {
    final v = double.tryParse(p);
    if (v == null || v < 0) return null;
    seconds = seconds * 60 + v;
  }
  return Duration(microseconds: (seconds * 1000000).round());
}

/// Formats as `H:MM:SS.mmm` for a `<res duration>` attribute: servers
/// commonly give milliseconds there, and a player may show the track length
/// from it, so dropping them loses something. Seek targets use
/// [formatUpnpDuration] instead — whole seconds, which every renderer
/// accepts.
String formatUpnpResDuration(Duration d) {
  final ms = d.inMilliseconds.remainder(1000);
  final base = formatUpnpDuration(d);
  return ms == 0 ? base : '$base.${ms.toString().padLeft(3, '0')}';
}

/// Formats as `H:MM:SS`, the form AVTransport Seek(REL_TIME) expects.
String formatUpnpDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return '$h:$m:$s';
}

/// DLNA time request with an optional exclusive end for a gap in the cache.
String formatTimeSeekRange(Duration position, [Duration? end]) {
  if (position.isNegative) throw ArgumentError.value(position, 'position');
  if (end != null && end <= position) throw ArgumentError.value(end, 'end');
  String seconds(Duration d) => (d.inMilliseconds / 1000).toStringAsFixed(3);
  return 'npt=${seconds(position)}-${end == null ? '' : seconds(end)}';
}

// Bound both forms before converting to microseconds. The looser UPnP
// duration parser also accepts minutes over 59 and fractional hours.
const _npt = r'(?:\d{1,9}:[0-5]\d:[0-5]\d|\d{1,12})(?:\.\d{1,3})?';
final _timeSeekResponse = RegExp(
    '^npt=($_npt)-($_npt|[*])/($_npt|[*])'
    r'(?: +bytes=\d+-\d+/(?:\d+|\*))?$',
    caseSensitive: false);

/// Actual start of a DLNA TimeSeekRange response. A server may return
/// seconds or H:MM:SS, with an unknown end or track length marked by '*'.
Duration? parseTimeSeekStart(String? header) => parseTimeSeekRange(header)?.start;

({Duration start, Duration? end, Duration? total})? parseTimeSeekRange(String? header) {
  final match = _timeSeekResponse.firstMatch(header?.trim() ?? '');
  if (match == null) return null;
  final start = parseUpnpDuration(match[1]);
  final end = parseUpnpDuration(match[2]);
  final total = parseUpnpDuration(match[3]);
  if (start == null || (end != null && end < start)) return null;
  if (total != null && (start >= total || (end != null && end > total))) return null;
  return (start: start, end: end, total: total);
}
