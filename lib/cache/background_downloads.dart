import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'device_storage.dart';
import 'partial_track.dart';

/// Whether the phone has granted background time for the cache writer.
/// A denied request never prevents ordinary foreground downloads.
class BackgroundDownloads extends ValueNotifier<bool> {
  static const _channel = MethodChannel('org.minstrelplayer/backgroundDownloads');

  Timer? _release;
  bool _enabled = false;
  bool _hasWork = false;
  bool _blocked = false;
  bool _expired = false;
  bool _busy = false;
  bool _disposed = false;

  BackgroundDownloads() : super(false) {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'expired') throw MissingPluginException();
      if (_disposed || (!value && !_busy)) return;
      // iOS ended the task or Android stopped the service. A start reply
      // already on its way from the phone can no longer grant this request.
      _expired = true;
      _blocked = true;
      // iOS may finish the accepted URLSession transfer after the short
      // process grant expires. Do not start another one on that grant.
      if (_incoming != null && defaultTargetPlatform == TargetPlatform.iOS) return;
      cancelRange();
      value = false;
    });
  }

  // A paused phone can hand one validated gap to the OS. An unvalidated
  // prefix or a transcoded track must stay with the foreground writer.
  File? _incoming;
  bool _cancelled = false;
  bool _paused = false;
  bool _cellular = false;

  void setRoute({required bool paused, required bool cellular}) {
    if (!paused || cellular != _cellular) cancelRange();
    _paused = paused;
    _cellular = cellular;
  }

  bool get canTransfer => _paused && _enabled && value && !_expired && !_disposed && _incoming == null;

  void cancelRange([PartialTrack? owner]) {
    final path = _incoming?.path;
    if (path == null || _cancelled || (owner != null && path != '${owner.file.path}.range')) return;
    _cancelled = true;
    unawaited(_signal('cancelRange', path));
  }

  Future<void> _signal(String method, String path) async {
    try {
      await _channel.invokeMethod<void>(method, path);
    } on Exception {
      // A late platform result will still be ignored.
    }
  }

  /// The platform can only stage a separate file. The progressive writer
  /// retains sole ownership of the partial file, its gaps and adoption.
  Future<bool> fetchRange(SatelliteDownload route, PartialTrack part, int start, int end,
      Future<void> Function(File) consume) async {
    if (!canTransfer || part.tag == null || end <= start) return false;
    final file = File('${part.file.path}.range');
    _incoming = file;
    _cancelled = false;
    try {
      final size = end - start;
      final space = await DeviceStorage.space();
      if (_cancelled || _expired || (space != null && space.free < 2 * size)) return false;
      Map<String, String>? headers;
      try {
        headers = await _channel.invokeMapMethod<String, String>('fetchRange', {
          'url': route.url.toString(),
          'certificate': route.certificate,
          'file': file.path,
          'length': size,
          'cellular': _cellular,
          'headers': {
            ...route.headers,
            HttpHeaders.acceptEncodingHeader: 'identity',
            'want-repr-digest': 'sha-256=10',
            HttpHeaders.rangeHeader: 'bytes=$start-${end - 1}',
            HttpHeaders.ifRangeHeader: part.tag!,
          },
        });
      } on Exception {
        return false;
      }
      if (_cancelled || headers == null) return false;
      final range = AudioByteRange.parse(headers[HttpHeaders.contentRangeHeader], size);
      final type = headers[HttpHeaders.contentTypeHeader]?.split(';').first.trim().toLowerCase();
      if (range == null || range.start != start || range.end != end - 1 || range.total != part.length ||
          headers[HttpHeaders.etagHeader] != part.tag || type != part.mimeType ||
          (headers[HttpHeaders.contentEncodingHeader] ?? 'identity') != 'identity' ||
          headers.containsKey('x-minstrel-transcoded')) {
        return false;
      }
      try {
        if (await file.length() != size || _cancelled) return false;
      } on FileSystemException {
        return false;
      }
      await consume(file);
      return true;
    } finally {
      try {
        await file.delete();
      } on FileSystemException {
        // No file on denial or cancellation. The cache also sweeps orphans.
      }
      if (defaultTargetPlatform == TargetPlatform.iOS) await _signal('rangeConsumed', file.path);
      _incoming = null;
      if (_expired && !_disposed) {
        value = false;
        if (_wanted) unawaited(_sync());
      }
    }
  }

  void update({required bool enabled, required bool hasWork}) {
    if (_disposed) return;
    if (_enabled != enabled) _blocked = false;
    if (!enabled) cancelRange();
    _enabled = enabled;
    // Keep one grant across consecutive tracks. Dropping it between
    // writers can leave Android unable to start again in the background.
    if (enabled && !hasWork && value) {
      _release ??= Timer(const Duration(seconds: 1), () {
        _release = null;
        _hasWork = false;
        unawaited(_sync());
      });
      return;
    }
    _release?.cancel();
    _release = null;
    _hasWork = hasWork;
    unawaited(_sync());
  }

  /// Resume and an explicit preference change allow another attempt.
  void resumed() {
    if (_disposed) return;
    _blocked = false;
    unawaited(_sync());
  }

  bool get _wanted => !_disposed && _enabled && _hasWork && !_blocked;

  Future<void> _sync() async {
    if (_busy || (_expired && _incoming != null && _enabled && !_disposed)) return;
    _busy = true;
    try {
      // Recheck the latest demand after every reply. A late grant for work
      // that has finished must be released without advertising it to listeners.
      var active = value;
      while (active != _wanted) {
        final start = _wanted;
        if (start) {
          // Consume the attempt before awaiting so a resume during a denied
          // request still permits a fresh attempt.
          _blocked = true;
          _expired = false;
        }
        try {
          final granted = await _channel.invokeMethod<bool>('setActive', start);
          active = start && granted == true && !_expired;
        } on Exception {
          // The platform may lack the channel or refuse background execution.
          active = false;
        }
        if (active) _blocked = false;
        if (!_disposed) value = active && _wanted;
      }
    } finally {
      _busy = false;
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    cancelRange();
    _disposed = true;
    _release?.cancel();
    _channel.setMethodCallHandler(null);
    unawaited(_sync());
    super.dispose();
  }
}
