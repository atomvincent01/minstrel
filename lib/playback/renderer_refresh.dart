import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'output.dart';
import 'renderer_output.dart';

/// One optional iOS background refresh, using the active queue's normal
/// status reports. Never open a renderer or send it a playback command.
class RendererRefresh {
  static const _channel = MethodChannel('org.minstrelplayer/rendererRefresh');
  RendererOutput? _output;
  Completer<bool>? _pending;
  OutputState? _before;
  bool _requestedRecovery = false;

  RendererRefresh() {
    _channel.setMethodCallHandler(_handle);
  }

  /// iOS can withdraw the task while the audio session checks for other apps.
  bool Function() get stillPending {
    final request = _pending;
    return () => request != null && identical(request, _pending);
  }

  void _connectionChanged() {
    if (_output?.connectionLost.value == true) _select(null);
  }

  void _select(RendererOutput? output) {
    if (identical(_output, output)) return;
    _finish(true);
    _output?.connectionLost.removeListener(_connectionChanged);
    _output = output;
    _output?.connectionLost.addListener(_connectionChanged);
    unawaited(_schedule(output != null));
  }

  Future<void> _schedule(bool active) async {
    try {
      await _channel.invokeMethod<void>('setActive', active);
    } on Exception catch (error) {
      debugPrint('Could not update background refresh: $error');
    }
  }

  Future<bool> _handle(MethodCall call) async {
    if (call.method == 'expire') {
      _finish(false);
      return false;
    }
    if (call.method != 'refresh') throw MissingPluginException();
    final out = _output;
    if (out == null || _pending != null || out.connectionLost.value) return false;
    _before = out.lastReport;
    _requestedRecovery = false;
    final pending = _pending = Completer<bool>();
    return pending.future.timeout(const Duration(seconds: 8), onTimeout: () {
      if (identical(_pending, pending)) _finish(false);
      return false;
    });
  }

  void _finish(bool success) {
    _pending?.complete(success);
    _pending = null;
    _before = null;
  }

  /// Republish only on a fresh report. A position extrapolated by the phone
  /// cannot establish which track the renderer is actually playing.
  bool update(RendererOutput? output, OutputState state, {required bool ready}) {
    _select(output);
    if (_pending == null || output == null || identical(_before, state) ||
        !identical(output.lastReport, state)) {
      return false;
    }
    if (ready) {
      _finish(true);
    } else if (_requestedRecovery) {
      return false;
    } else {
      _requestedRecovery = true;
    }
    return true;
  }
}
