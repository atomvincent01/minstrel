import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

import 'output.dart';
import 'queued_audio_source.dart';

/// Plays on this device with just_audio. The whole queue is handed to the
/// player as one playlist, which ExoPlayer and AVQueuePlayer play gaplessly.
class LocalOutput implements Output {
  final AudioPlayer _player = AudioPlayer();
  final _states = BehaviorSubject<OutputState>.seeded(OutputState.idle);
  late final StreamSubscription<void> _sub;

  LocalOutput() {
    _sub = Rx.combineLatest4(
      _player.playerStateStream,
      _player.positionStream,
      _player.durationStream,
      _player.currentIndexStream,
      (PlayerState ps, Duration pos, Duration? dur, int? idx) => OutputState(
        playing: ps.playing && ps.processingState != ProcessingState.completed,
        buffering: ps.processingState == ProcessingState.loading ||
            ps.processingState == ProcessingState.buffering,
        completed: ps.processingState == ProcessingState.completed,
        index: idx ?? -1,
        position: pos,
        duration: dur,
      ),
    ).listen(_states.add, onError: (Object e) {
      _states.add(OutputState(error: e.toString(), index: _states.value.index));
    });
  }

  @override
  String get id => 'local';
  @override
  String get name => 'This device';
  @override
  bool get isLocal => true;

  @override
  Future<List<ProtocolInfo>> sinks() async =>
      Platform.isAndroid ? LocalSinks.android : LocalSinks.apple;

  /// Where a queued track's bytes actually come from, which the offline
  /// cache uses to play its own copy.
  ///
  /// Substituted here rather than in the queue so that the queue, the
  /// metadata and the saved snapshot stay expressed as home URLs: a cached
  /// file can be evicted between runs, and a saved queue that named one
  /// would come back broken.
  DidlResource Function(QueueEntry)? sourceFor;

  /// Only new progressive tracks need late binding. Leave playlist URLs
  /// and the default (preloading off) on the native player's normal path.
  http.Client? preloadClient;

  Uri? get cachedOrigin {
    final source = _player.sequenceState.currentSource;
    return source is QueuedAudioSource ? source.cachedOrigin : null;
  }

  AudioSource _source(QueueEntry e) {
    final client = preloadClient;
    final resolve = sourceFor;
    if (client != null && resolve != null && e.resource.isHttp &&
        e.resource.playlistExtension == null && !e.resource.uri.path.endsWith('.mpd')) {
      return QueuedAudioSource(e, resolve, client);
    }
    return AudioSource.uri(resolve?.call(e).uri ?? e.resource.uri);
  }

  Stream<List<QueueEntry>> upcoming(int count) => Rx.combineLatest3(
        _player.sequenceStateStream,
        states,
        _player.bufferedPositionStream,
        (SequenceState q, OutputState s, Duration b) => preloadWindow(q, s, b, count),
      ).distinct(listEquals);

  /// The audio handler physically reorders the sequence for shuffle. A
  /// seek, pause or thin buffer gives playback the entire connection.
  @visibleForTesting
  static List<QueueEntry> preloadWindow(SequenceState queue, OutputState state, Duration buffered, int count) {
    final at = queue.currentIndex;
    if (at == null || at != state.index || !state.playing || state.buffering ||
        state.completed || state.error != null || queue.loopMode == LoopMode.one) {
      return const [];
    }
    final duration = state.duration;
    final complete = duration != null && duration > Duration.zero && buffered >= duration;
    if (!complete && buffered - state.position < const Duration(seconds: 12)) return const [];
    final result = <QueueEntry>[];
    final sources = queue.sequence;
    for (var offset = 1; offset <= count && offset < sources.length; offset++) {
      if (at + offset >= sources.length && queue.loopMode != LoopMode.all) break;
      final source = sources[(at + offset) % sources.length];
      if (source is QueuedAudioSource) result.add(source.entry);
    }
    return result;
  }

  @override
  Stream<OutputState> get states => _states.stream;
  @override
  OutputState get state => _states.value;

  @override
  Future<void> load(List<QueueEntry> entries, int index,
      {Duration position = Duration.zero, bool play = true}) async {
    await _player.setAudioSources(
      [for (final e in entries) _source(e)],
      initialIndex: index,
      initialPosition: position,
      preload: false,
    );
    if (play) unawaited(_player.play());
  }

  /// The local player never survives an app restart.
  @override
  Future<List<QueueEntry>?> attach(List<QueueEntry> saved) async => null;

  @override
  Future<void> insert(int at, List<QueueEntry> entries) =>
      _player.insertAudioSources(at, [for (final e in entries) _source(e)]);
  @override
  Future<void> removeAt(int at) => _player.removeAudioSourceAt(at);
  @override
  Future<void> move(int from, int to) => _player.moveAudioSource(from, to);

  /// One move per entry out of place: the player keeps the current track
  /// playing through moves, which it wouldn't through a new playlist.
  @override
  Future<void> reorder(List<QueueEntry> from, List<QueueEntry> to) async {
    final list = List.of(from);
    for (var i = 0; i < to.length && i < list.length; i++) {
      var j = i;
      while (j < list.length && !identical(list[j], to[i])) {
        j++;
      }
      if (j == list.length || j == i) continue;
      await _player.moveAudioSource(j, i);
      list.insert(i, list.removeAt(j));
    }
  }

  @override
  Future<void> setRepeat(QueueRepeat mode) => _player.setLoopMode(switch (mode) {
        QueueRepeat.off => LoopMode.off,
        QueueRepeat.all => LoopMode.all,
        QueueRepeat.one => LoopMode.one,
      });

  @override
  Future<void> play() async {
    if (_player.processingState == ProcessingState.completed) {
      await _player.seek(Duration.zero, index: 0);
    } else if (_player.processingState == ProcessingState.idle && _player.audioSources.isNotEmpty) {
      // Stopped by an error: typically a stream that broke while paused,
      // such as a home whose proxy gave up during a long outage (driving
      // home). The player may still count itself as playing, which makes
      // play() do nothing, so load the queue again where it was.
      final index = _player.currentIndex ?? 0;
      final position = _player.position;
      await _player.pause();
      await _player.setAudioSources(List.of(_player.audioSources),
          initialIndex: index, initialPosition: position, preload: false);
    }
    unawaited(_player.play()); // completes only when playback pauses
  }

  @override
  Future<void> pause() => _player.pause();
  @override
  Future<void> stop() => _player.stop();
  @override
  Future<void> clear() async {
    await _player.stop();
    await _player.clearAudioSources();
  }
  @override
  Future<void> seek(Duration position) => _player.seek(position);
  @override
  Future<void> skipTo(int index) => _player.seek(Duration.zero, index: index);

  Future<void> setVolume(double v) => _player.setVolume(v);

  @override
  Future<void> dispose() async {
    await _sub.cancel();
    await _player.dispose();
    await _states.close();
  }
}
