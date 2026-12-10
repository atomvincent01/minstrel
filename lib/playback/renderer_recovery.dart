import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'audio_handler.dart';
import 'renderer_output.dart';

/// Keeps the selected WiiM and its last known playback state until its live
/// queue can be read again or the listener explicitly leaves the device.
class RendererRecovery {
  RendererRecovery(this.registry, this.player);

  final DeviceRegistry registry;
  final MinstrelAudioHandler player;
  final notice = ValueNotifier<String?>(null);
  RendererOutput? _selected;
  RendererOutput? _missing;
  Timer? _retry;
  Timer? _warn;

  void start() {
    registry.changes.listen((_) => _check());
    player.outputListenable.addListener(_select);
    _select();
  }

  void _select() {
    _selected?.connectionLost.removeListener(_check);
    _reset();
    final out = player.output;
    _selected = out is RendererOutput ? out : null;
    _selected?.connectionLost.addListener(_check);
    _check();
  }

  void _check() {
    final out = _selected;
    if (out == null) return;
    if (registry.renderer(out.id) != null && !out.connectionLost.value) {
      if (identical(_missing, out) && out.renderer.strategy != QueueStrategy.wiim) _reset();
      return;
    }
    _schedule(out);
  }

  /// iPadOS may have suspended polling entirely while the WiiM advanced or
  /// another controller edited its queue. Read the device again on return.
  void resumed() {
    final out = _selected;
    if (out == null || _missing != null || out.renderer.strategy != QueueStrategy.wiim || out.state.index < 0) return;
    final found = registry.renderer(out.id);
    if (found != null) unawaited(player.adopt(RendererOutput(found)));
  }

  void _schedule(RendererOutput out) {
    if (_missing != null) return;
    _missing = out;
    if (out.renderer.strategy == QueueStrategy.wiim) {
      _warn = Timer(const Duration(seconds: 30), () => notice.value = out.name);
    }
    _retry = Timer(const Duration(seconds: 4), () => _recover(out));
  }

  Future<void> _recover(RendererOutput out) async {
    if (!identical(_missing, out)) return;
    if (out.renderer.strategy != QueueStrategy.wiim) {
      if (registry.renderer(out.id) == null) await disconnect();
      if (identical(_missing, out)) _reset();
      return;
    }
    try {
      var found = registry.renderer(out.id);
      if (found == null) {
        await registry.refresh();
        found = registry.renderer(out.id);
      }
      if (!identical(_missing, out)) return;
      if (found != null && await player.adopt(RendererOutput(found))) {
        if (identical(_missing, out)) _reset();
        return;
      }
      // Discovery may still list the old address after a network change.
      if (found != null && identical(_missing, out)) await registry.refresh();
    } on Exception {
      // Network discovery can also fail while the interface is coming back.
    }
    if (identical(_missing, out)) {
      _retry = Timer(const Duration(seconds: 5), () => _recover(out));
    }
  }

  Future<void> disconnect() async {
    if (_missing == null) return;
    _selected?.connectionLost.removeListener(_check);
    _selected = null;
    _reset();
    await player.dropOutput();
  }

  void _reset() {
    _retry?.cancel();
    _warn?.cancel();
    _missing = null;
    notice.value = null;
  }
}
