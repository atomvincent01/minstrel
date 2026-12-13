import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio_handler.dart';
import 'renderer_output.dart';

/// Restores the last output and keeps a selected WiiM through network loss.
class RendererRecovery {
  RendererRecovery(this.registry, this.player, {this.open = RendererOutput.new});

  final DeviceRegistry registry;
  final MinstrelAudioHandler player;
  final RendererOutput Function(MediaRenderer) open;
  static const _outputKey = 'lastOutput';
  String? _savedId;
  String _savedName = 'your last output';
  bool _inCar = false;
  StreamSubscription<void>? _waitingForPause;
  final notice = ValueNotifier<String?>(null);
  RendererOutput? _selected;
  Timer? _retry;
  Timer? _warn;

  void start(SharedPreferences prefs, {QueueSnapshot? snapshot, Stream<bool>? carConnection}) {
    // Keep the stable UDN and a label for the dialog. Only discovery knows
    // the current address. An explicit local choice overrides old snapshots.
    if (prefs.get(_outputKey) case [final String id, final String name] when id.isNotEmpty) {
      _savedId = id;
      if (name.isNotEmpty) _savedName = name;
    }
    Future<void> remember(String id, String name) async {
      _savedId = id;
      _savedName = name;
      try {
        if (!await prefs.setStringList(_outputKey, [id, name])) {
          debugPrint('Could not remember the selected output.');
        }
      } on Exception catch (error) {
        debugPrint('Could not remember the selected output: $error');
      }
    }

    player.restore(snapshot, outputId: _savedId);
    final restoring = player.restoredOutputId;
    if (_savedId == null && restoring != null) unawaited(remember(restoring, _savedName));

    void changed() {
      final out = player.output;
      if (!_inCar) unawaited(remember(out.id, out.name));
      _select();
    }

    registry.changes.listen((_) => _check());
    player.outputListenable.addListener(changed);
    player.restoringOutput.addListener(() {
      // Cancelling a startup attempt leaves the phone selected, so there
      // is no physical output change to notify the listener above.
      if (player.output.isLocal && player.restoredOutputId == null) changed();
    });
    player.pendingRenderer.addListener(_select);
    carConnection?.asyncMap(_carChanged).listen(null,
        onError: (Object error) => debugPrint('Could not read the car connection: $error'));
    _select();
  }

  Future<void> _carChanged(bool connected) async {
    if (_inCar == connected) return;
    _inCar = connected;
    _reset();
    if (connected) {
      // Detach without sending Stop to the home renderer. This also invalidates
      // an outstanding read, even when the phone is still the current output.
      await player.dropOutput();
    } else if (player.output.isLocal && player.pendingRenderer.value == null) {
      player.restoreOutput(_savedId);
      _check();
    }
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
    if (_inCar) return;
    final pending = player.pendingRenderer.value;
    if (pending != null) {
      _schedule(pending.udn, pending.name);
      return;
    }
    final restoring = player.restoredOutputId;
    if (restoring != null) {
      // The phone may still be playing as the car disconnects.
      if (player.localPlaybackActive) {
        _waitingForPause ??= player.playbackState.listen((_) {
          if (!player.localPlaybackActive) _select();
        });
        return;
      }
      _schedule(restoring, _savedName);
      return;
    }
    final out = _selected;
    if (out == null) return;
    if (registry.renderer(out.id) != null && !out.connectionLost.value) {
      if (_retry != null && out.renderer.strategy != QueueStrategy.wiim) _reset();
      return;
    }
    if (out.renderer.strategy == QueueStrategy.wiim) {
      _schedule(out.id, out.name);
    } else {
      // Other active renderers retain their existing grace period before
      // returning to the phone if discovery still cannot see them.
      _retry ??= Timer(_grace, () {
        if (registry.renderer(out.id) == null) {
          unawaited(disconnect());
        } else {
          _reset();
        }
      });
    }
  }

  /// iPadOS may have suspended polling entirely while the WiiM advanced or
  /// another controller edited its queue. Read the device again on return.
  void resumed() {
    final out = _selected;
    if (_inCar || out == null || _retry != null || out.renderer.strategy != QueueStrategy.wiim || out.state.index < 0) return;
    final found = registry.renderer(out.id);
    if (found != null) unawaited(player.adopt(open(found)));
  }

  static const _grace = Duration(seconds: 4);

  void _schedule(String udn, String name) {
    if (_retry != null) return;
    _warn = Timer(const Duration(seconds: 8), () => notice.value = registry.renderer(udn)?.name ?? name);
    _retry = Timer(_grace, () => _recover(udn));
  }

  Future<void> _recover(String udn) async {
    final retry = _retry;
    if (!player.connectingRenderer) {
      try {
        var found = registry.renderer(udn);
        if (found == null) {
          await registry.refresh();
          found = registry.renderer(udn);
        }
        if (_retry != retry) return;
        if (found != null && await player.adopt(open(found))) {
          if (_retry == retry) _reset();
          return;
        }
        // Discovery may still list the old address after a network change.
        if (found != null && _retry == retry) await registry.refresh();
      } on Exception {
        // Network discovery can also fail while the interface is coming back.
      }
    }
    if (_retry == retry) {
      _retry = Timer(const Duration(seconds: 5), () => _recover(udn));
    }
  }

  Future<void> disconnect() async {
    if (_retry == null) return;
    if (player.pendingRenderer.value != null) {
      await player.switchOutput(player.output);
      return;
    }
    _selected?.connectionLost.removeListener(_check);
    _selected = null;
    _reset();
    await player.dropOutput();
  }

  void _reset() {
    unawaited(_waitingForPause?.cancel());
    _waitingForPause = null;
    _retry?.cancel();
    _retry = null;
    _warn?.cancel();
    notice.value = null;
  }
}
