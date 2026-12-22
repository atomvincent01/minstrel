import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

enum _Hold { interruption, untilPlay }

/// Keeps Minstrel the phone's audio app on iOS while a renderer plays.
///
/// iOS shows lock screen and Control Center controls only for the app
/// playing audio, and suspends background apps that aren't. Casting plays
/// nothing on the phone, so without this the lock screen has no controls,
/// and a suspended app can't hand the renderer its next track. Looping
/// silence in the normal music session fixes both. Like any music app it
/// stops other apps' audio when casting starts; an app that then takes the
/// audio back takes the lock screen too, and the renderer plays on.
///
/// The silence plays while the renderer does and pauses when it pauses, so
/// the lock screen keeps the controls to resume it.
class KeepAlive {
  final AVAudioSession _session;
  final AudioPlayer Function() _createPlayer;
  final bool Function() _canRecover;

  KeepAlive(this._canRecover, {AVAudioSession? session, AudioPlayer Function()? createPlayer})
      : _session = session ?? AVAudioSession(),
        _createPlayer = createPlayer ?? (() => AudioPlayer(handleInterruptions: false));

  AudioPlayer? _player;
  StreamSubscription<AVAudioSessionInterruptionNotification>? _interruptions;
  StreamSubscription<AVAudioSessionRouteChange>? _routes;
  int _command = 0;
  bool _checking = false;
  _Hold? _hold;
  bool _ready = false;

  /// The renderer can keep playing after iOS has suspended the silent loop.
  bool _playing = false;

  bool get running => _player != null;

  /// The renderer can already be playing while the iOS session is starting,
  /// or keep playing after another app has interrupted the session.
  bool get playing => _ready && _player!.playing && _player!.processingState == ProcessingState.ready;

  /// [active]: a renderer queue is loaded. [playing]: it's playing (or
  /// buffering).
  void update({required bool active, required bool playing}) {
    if (!active) {
      _stop();
    } else if (!running) {
      _playing = playing;
      unawaited(_start());
    } else if (playing != _playing) {
      _playing = playing;
      if (playing && _hold == _Hold.interruption) return;
      if (playing && _hold == _Hold.untilPlay) {
        _hold = null;
        unawaited(recover());
      } else {
        _setPlaying(playing);
      }
    }
  }

  void _setPlaying(bool play) {
    final command = ++_command;
    _checking = false;
    if (!_ready) return;
    final p = _player!;
    // play() completes only when the loop stops. An activation error can
    // leave just_audio's optimistic playing flag set.
    unawaited((play ? p.play() : p.pause()).catchError((Object error) {
      if (command != _command) return;
      debugPrint('Could not update the iOS renderer session: $error');
      if (play && p.playing) _setPlaying(false);
    }));
  }

  void _interrupt(AVAudioSessionInterruptionNotification event) {
    if (event.type == AVAudioSessionInterruptionType.began) {
      // The generic interruption stream drops this delayed notification.
      // just_audio can still report playing and ignore another play().
      if (event.wasSuspended == true) {
        unawaited(recover(suspended: true));
      } else {
        _hold ??= _Hold.interruption;
        _setPlaying(false);
      }
    } else if (_hold == _Hold.interruption) {
      if (event.options.contains(AVAudioSessionInterruptionOptions.shouldResume)) {
        _hold = null;
        unawaited(recover());
      } else {
        _hold = _Hold.untilPlay;
      }
    }
  }

  /// Only restart the local silent player. A genuine suspension invalidates
  /// even a loop that still claims to be playing.
  Future<void> recover({bool suspended = false, bool Function()? stillNeeded}) async {
    final p = _player;
    if (p == null || !_ready || !_playing || _hold != null || _checking || (!suspended && p.playing)) return;
    final command = ++_command;
    _checking = true;
    try {
      if (p.playing) await p.pause();
      if (command != _command || !_canRecover()) return;
      if (await _session.isOtherAudioPlaying) return;
      if (command == _command && _canRecover() && (stillNeeded == null || stillNeeded())) _setPlaying(true);
    } on Exception catch (error) {
      debugPrint('Could not restore the iOS renderer session: $error');
    } finally {
      if (command == _command) _checking = false;
    }
  }

  Future<void> _start() async {
    final p = _player = _createPlayer();
    _interruptions = _session.interruptionNotificationStream.listen(_interrupt);
    _routes = _session.routeChangeStream.listen((change) {
      if (change.reason == AVAudioSessionRouteChangeReason.oldDeviceUnavailable) {
        _hold = _Hold.untilPlay;
        _setPlaying(false);
      }
    });
    try {
      await p.setLoopMode(LoopMode.one);
      await p.setAudioSource(AudioSource.asset('assets/silence.wav'));
      if (!identical(_player, p)) return;
      _ready = true;
      if (_playing && _hold == null) _setPlaying(true);
    } on Object {
      // Without it, the queue still catches up when the app is reopened.
      if (identical(_player, p)) _stop();
    }
  }

  void _stop() {
    final p = _player;
    if (p == null) return;
    unawaited(_interruptions?.cancel());
    unawaited(_routes?.cancel());
    _command++;
    _checking = false;
    _hold = null;
    _player = null;
    _ready = false;
    unawaited(p.dispose());
  }
}
