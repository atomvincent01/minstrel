import 'dart:async';

import 'package:just_audio/just_audio.dart';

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
  AudioPlayer? _player;
  bool _ready = false;

  /// What the renderer was last doing. The silence follows its changes
  /// only, so after another app interrupts it, it doesn't take the audio
  /// back until the renderer is paused and played again.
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
      if (_ready) unawaited(playing ? _player!.play() : _player!.pause());
    }
  }

  Future<void> _start() async {
    final p = _player = AudioPlayer();
    try {
      await p.setLoopMode(LoopMode.one);
      await p.setAudioSource(AudioSource.asset('assets/silence.wav'));
      if (!identical(_player, p)) return;
      _ready = true;
      if (_playing) unawaited(p.play());
    } on Object {
      // Without it, the queue still catches up when the app is reopened.
      if (identical(_player, p)) _stop();
    }
  }

  void _stop() {
    final p = _player;
    _player = null;
    _ready = false;
    p?.dispose();
  }
}
