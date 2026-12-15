import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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
      value = false;
    });
  }

  void update({required bool enabled, required bool hasWork}) {
    if (_disposed) return;
    if (_enabled != enabled) _blocked = false;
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
    if (_busy) return;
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
    _disposed = true;
    _release?.cancel();
    _channel.setMethodCallHandler(null);
    unawaited(_sync());
    super.dispose();
  }
}
