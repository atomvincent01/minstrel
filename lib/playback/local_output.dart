import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

import '../cache/cache_fetcher.dart';
import 'cache_audio_channel.dart';
import 'output.dart';
import 'queued_audio_source.dart';

/// Plays on this device with just_audio. The whole queue is handed to the
/// player as one playlist, which ExoPlayer and AVQueuePlayer play gaplessly.
class LocalOutput implements Output {
  final AudioPlayer _player;
  final _states = BehaviorSubject<OutputState>.seeded(OutputState.idle);
  final _subscriptions = CompositeSubscription();

  LocalOutput({AudioPlayer? player, AudioSession? session})
      : _player = player ?? AudioPlayer(handleInterruptions: session == null) {
    Rx.combineLatest4(
      _player.playerStateStream,
      _player.positionStream,
      _player.durationStream,
      _player.currentIndexStream,
      (PlayerState ps, Duration pos, Duration? dur, int? idx) {
        final sameTrack = _track != null && _track == _player.sequenceState.currentSource;
        final completed = _finished || ps.processingState == ProcessingState.completed;
        // A system pause can arrive between ticks. Use its actual offset
        // before the app is suspended, even if the decoder later goes idle.
        if (!ps.playing && ps.processingState == ProcessingState.ready && idx == _player.currentIndex) {
          pos = _resumePosition(_player.position);
          if (sameTrack && pos > Duration.zero) _position = pos;
        }
        return OutputState(
          playing: ps.playing && !completed,
          paused: !ps.playing && ps.processingState == ProcessingState.ready && !completed,
          buffering: !completed && (ps.processingState == ProcessingState.loading ||
              ps.processingState == ProcessingState.buffering ||
              (ps.processingState == ProcessingState.idle && ps.playing && _canRecover)),
          completed: completed,
          index: idx ?? -1,
          position: pos == Duration.zero && sameTrack && !completed &&
              (!ps.playing || ps.processingState != ProcessingState.ready)
              ? _position
              : pos,
          duration: dur,
        );
      },
    ).listen(_publish, onError: _reportError).addTo(_subscriptions);
    if (session != null) {
      // Serialize the native pause and resume. A call can end while the
      // decoder is still pausing. Route loss and user commands take priority.
      session.interruptionEventStream.asyncMap(_interrupt).listen(null, onError: _reportError).addTo(_subscriptions);
      session.becomingNoisyEventStream.asyncMap((_) => pause())
          .listen(null, onError: _reportError).addTo(_subscriptions);
    }
  }

  AudioSource? _interrupted;

  /// Losing the car during a call must not start music on the handset.
  void cancelAutoResume() {
    if (_interrupted != null) _beginCommand();
  }

  Future<void> _interrupt(AudioInterruptionEvent event) async {
    // Music uses system ducking. A navigation prompt does not interrupt playback.
    if (event.type == AudioInterruptionType.duck) return;
    final source = _player.sequenceState.currentSource;
    if (event.begin) {
      // iOS only tells us whether to resume at the end. On Android,
      // unknown means permanent loss of audio focus.
      final transient = event.type == AudioInterruptionType.pause || defaultTargetPlatform == TargetPlatform.iOS;
      if (!transient) cancelAutoResume();
      if (!_player.playing || _finished || _player.processingState == ProcessingState.completed) return;
      final paused = pause();
      if (transient) _interrupted = source;
      await paused;
    } else {
      try {
        if (event.type == AudioInterruptionType.pause && _interrupted != null && _interrupted == source &&
            !_player.playing && _player.processingState != ProcessingState.completed) {
          // Keep the new Play command cancellable while it reopens the queue.
          final resumed = play();
          _interrupted = source;
          await resumed;
        }
      } finally {
        _interrupted = null;
      }
    }
  }

  /// Null until the current track's source is known.
  final playingFromCache = ValueNotifier<bool?>(null);

  /// Follow the original URL even when the decoder opens a local copy.
  /// Two consecutive streams can belong to different homes.
  final preloadHome = ValueNotifier<String?>(null);

  void _updatePreloadHome(IndexedAudioSource? source) {
    final active = _player.playing && _player.processingState != ProcessingState.completed;
    final uri = active && preloadClient != null && source is QueuedAudioSource ? source.entry.resource.uri : null;
    preloadHome.value = uri != null && HomeProxy.isHomeUrl(uri) ? uri.pathSegments.elementAtOrNull(1) : null;
  }

  void _publish([OutputState? next]) {
    if (_states.isClosed) return;
    // A request can finish after a skip or while preparing the next track.
    // Only the player's current source can change the label or end recovery.
    final source = _player.sequenceState.currentSource;
    _updatePreloadHome(source);
    if (preloadClient == null && _player.playing && next != null) {
      // Without an upcoming window, a selected partial download still
      // needs to know when to resume or yield to a different track.
      cacheFetcher?.current(source is QueuedAudioSource ? source.entry : null);
    }
    playingFromCache.value = switch (source) {
      QueuedAudioSource() => source.playingFromCache,
      UriAudioSource(uri: Uri(scheme: 'file')) => true,
      UriAudioSource(uri: Uri(scheme: 'http' || 'https')) => false,
      _ => null,
    };
    if (source is QueuedAudioSource && source.blocked) {
      _cancelRecovery();
      final index = _player.currentIndex ?? -1;
      if (state.index != index || state.error == null) {
        _states.add(OutputState(error: 'Track unavailable', index: index));
      }
    } else if (next != null) {
      _states.add(next);
      _watchProgress();
    }
  }

  void _reportError(Object error) => _states.add(OutputState(error: error.toString(), index: state.index));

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
  http.Client? _preloadClient;
  http.Client? get preloadClient => _preloadClient;
  set preloadClient(http.Client? client) {
    _preloadClient = client;
    _updatePreloadHome(_player.sequenceState.currentSource);
  }

  CacheFetcher? cacheFetcher;

  Uri? get cachedOrigin {
    final source = _player.sequenceState.currentSource;
    return source is QueuedAudioSource ? source.cachedOrigin : null;
  }

  CacheAudioChannel? _readers;

  DidlResource _resolve(QueueEntry entry) => sourceFor?.call(entry) ?? entry.resource;

  AudioSource _source(QueueEntry e) {
    final client = preloadClient;
    final resource = _resolve(e);
    final file = resource.uri.isScheme('file');
    final progressive = e.resource.playlistExtension == null && !e.resource.uri.path.endsWith('.mpd');
    if (sourceFor != null && e.resource.isHttp && (file ||
        (progressive && (client != null || cacheFetcher?.hasPartial(e) == true)))) {
      if (!file) _readers ??= CacheAudioChannel(_player);
      return QueuedAudioSource(e, _resolve, client, cache: cacheFetcher, onSourceChanged: _publish,
          file: file ? resource : null);
    }
    return AudioSource.uri(resource.uri);
  }

  Stream<List<QueueEntry>> upcoming(int count) => Rx.combineLatest3(
        _player.sequenceStateStream.doOnData((q) {
          final source = q.currentSource;
          if (source is QueuedAudioSource) cacheFetcher?.current(source.entry);
        }),
        states,
        _player.bufferedPositionStream,
        (SequenceState q, OutputState s, Duration b) {
          final window = preloadWindow(q, s, b, count);
          // The reserve can change even when the upcoming tracks stay the same.
          cacheFetcher?.playbackReserve = window.isEmpty ? Duration.zero : b - s.position;
          return window;
        },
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
    final current = queue.currentSource;
    final caching = current is QueuedAudioSource && current.cachedOrigin != null;
    if (!complete && !caching && buffered - state.position < const Duration(seconds: 12)) return const [];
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

  // just_audio keeps playing true across network errors, including idle.
  // An interruption, like a user pause, turns it off.
  bool get _canRecover {
    final source = _player.sequenceState.currentSource;
    return source is QueuedAudioSource && !source.blocked &&
        (preloadClient != null || source.client == null || source.completeFile);
  }
  Timer? _stall;
  AudioSource? _track;
  Duration _position = Duration.zero;
  static const _startupGrace = Duration(seconds: 30);
  static const _grace = Duration(seconds: 8);
  bool _starting = false;
  bool _handoff = false;
  bool _finished = false;
  Duration _delay = _grace;
  int _command = 0;

  int _beginCommand() {
    _interrupted = null;
    _cancelRecovery();
    _finished = false;
    return ++_command;
  }

  void _cancelRecovery() {
    _stall?.cancel();
    _stall = null;
    _delay = _grace;
  }

  Duration _resumePosition(Duration now) {
    // The seek-bar clock can run past the buffer. After a seek or resume
    // the reported buffer can itself lag behind the decoder's last sample.
    final event = _player.playbackEvent;
    final buffered = event.bufferedPosition;
    final ready = event.processingState == ProcessingState.ready;
    final limit = buffered < event.updatePosition ? event.updatePosition : buffered;
    return ready && buffered > Duration.zero && now > limit ? limit : now;
  }

  void _watchProgress() {
    if (!_player.playing || _player.processingState == ProcessingState.completed) {
      _cancelRecovery();
      return;
    }
    final source = _player.sequenceState.currentSource;
    final ready = _player.processingState == ProcessingState.ready;
    final now = _player.position;
    final changed = source != _track;
    // At an automatic handoff the decoder may still report the previous
    // track's tail. Do not seek the new track to that stale position.
    if (changed) _handoff = _track != null;
    if (ready || now == Duration.zero) _handoff = false;
    final position = _handoff ? Duration.zero : _resumePosition(now);
    // A failed reload may report zero. Only progress or an explicit
    // change of track/position should move the resume point.
    if (changed || position > _position || (ready && now > Duration.zero && now < _position)) {
      _cancelRecovery();
      // Allow the initial request to finish even when the player reports
      // a saved offset or switches from loading to buffering.
      if (changed) _starting = true;
      if (ready && position > Duration.zero) _starting = false;
      _track = source;
      _position = position;
    }
    // Let the native player advance first. A local file needs no network grace.
    if (_atEnd) {
      _stall ??= Timer(_grace, _recover);
    } else if (_canRecover) {
      if (_stall == null) {
        final coldStart = _starting && source is QueuedAudioSource && !source.completeFile && !source.needsReopen;
        _stall = Timer(coldStart ? _startupGrace : _delay, _recover);
      }
    } else {
      _cancelRecovery();
    }
  }

  bool get _atEnd {
    final event = _player.playbackEvent;
    final duration = event.duration;
    return event.currentIndex == _player.currentIndex &&
        (event.processingState == ProcessingState.ready || event.processingState == ProcessingState.buffering) &&
        duration != null && duration > Duration.zero && _position >= duration && _player.position >= duration &&
        (event.updatePosition >= duration || event.bufferedPosition >= duration);
  }

  Future<void> _recover() async {
    final timer = _stall;
    _watchProgress();
    if (_stall != timer) return;
    try {
      // Reopening an exhausted track at EOF can replay its last samples.
      if (_atEnd) {
        final next = _player.nextIndex;
        if (next != null) {
          await skipTo(next);
        } else {
          _finished = true;
          await _player.pause();
        }
        return;
      }
      // Two reloads without progress on a complete local file cannot be
      // fixed by waiting for the network. A user can still explicitly retry.
      final source = _player.sequenceState.currentSource;
      if (source is QueuedAudioSource && source.completeFile && _delay >= const Duration(seconds: 32)) {
        source.stopRetries();
        return;
      }
      // Replacing the same playlist preserves play intent and gapless order.
      // Retain the timer as the attempt token until the native load finishes.
      _starting = false;
      if (_delay < const Duration(seconds: 32)) _delay *= 2;
      await _setQueue(_player.currentIndex ?? 0, _position).timeout(_grace);
    } on TimeoutException {
      if (_stall == timer) _watchProgress();
      if (_stall == timer) {
        // A hung native prepare can block even another load. Stop invalidates
        // it synchronously. Play reactivates the pending queue and offset.
        unawaited(_player.stop());
        _start();
      }
    } on PlayerException {
      // Still offline. Keep the last known position across further retries.
    } on PlayerInterruptedException {
      // A newer command has taken over the queue.
    } finally {
      if (_stall == timer) {
        _stall = null;
        _watchProgress();
      }
    }
  }

  Future<void> _setQueue(int index, Duration position, {List<QueueEntry>? entries}) {
    final queue = entries == null ? List.of(_player.audioSources) : [for (final e in entries) _source(e)];
    final current = queue.elementAtOrNull(index);
    if (entries == null && current is QueuedAudioSource && current.needsReopen) {
      queue[index] = _source(current.entry);
      // A retry can switch the transport without advancing the queue.
      // Keep the saved position and retry budget even if prepare reports zero.
      if (_track == current) _track = queue[index];
    }
    return _player.setAudioSources(queue, initialIndex: index, initialPosition: position, preload: false);
  }

  void _start() {
    final command = _command;
    // play() completes only on pause or completion.
    unawaited(_player.play().catchError((Object error) {
      if (command == _command) _reportError(error);
    }));
  }

  @override
  Future<void> load(List<QueueEntry> entries, int index,
      {Duration position = Duration.zero, bool play = true}) =>
      _replace(index, position, entries: entries, play: play);

  Future<void> _replace(int index, Duration position, {List<QueueEntry>? entries, required bool play}) async {
    final command = _beginCommand();
    _track = null;
    if (_player.sequenceState.currentSource is QueuedAudioSource && _player.processingState == ProcessingState.loading) {
      // just_audio ignores seeks during loading. Release a hung prepare
      // before applying a new target or replacing the queue.
      await _player.stop();
    } else if (entries == null || !play) {
      await _player.pause();
    }
    if (command != _command) return;
    final playing = _player.playing;
    if (entries != null) {
      cacheFetcher?.retry(entries[index]);
    } else {
      final target = _player.audioSources.elementAtOrNull(index);
      if (target is QueuedAudioSource) target.retry();
    }
    await _setQueue(index, position, entries: entries);
    if (play && !playing && command == _command) _start();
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
    final source = _player.sequenceState.currentSource;
    final completed = _finished || _player.processingState == ProcessingState.completed;
    final waiting = _player.processingState == ProcessingState.loading ||
        _player.processingState == ProcessingState.buffering;
    final cached = !_player.playing && source is QueuedAudioSource && source.needsReopen;
    // A second Play on an already active player is otherwise a no-op that
    // keeps resetting the watchdog. Reopen a stuck decoder at its last offset.
    final stalled = waiting && _canRecover;
    final known = _track != null && _track == source;
    final reset = !_player.playing && known && _position > Duration.zero && _player.position == Duration.zero;
    if (!completed && (reset || stalled || cached ||
        (source is QueuedAudioSource && source.blocked && !source.missing) ||
        (_player.processingState == ProcessingState.idle && _player.audioSources.isNotEmpty))) {
      // Stopped by an error: typically a stream that broke while paused,
      // such as a home whose proxy gave up during a long outage (driving
      // home). The player may still count itself as playing, which makes
      // play() do nothing, so load the queue again where it was.
      return _replace(_player.currentIndex ?? 0, known ? _position : _player.position, play: true);
    }
    final command = _beginCommand();
    if (completed) {
      _track = null;
      await _player.seek(Duration.zero, index: _player.nextIndex ?? 0);
    }
    if (command == _command) {
      _start();
      _watchProgress();
    }
  }

  @override
  Future<void> pause() {
    _beginCommand();
    return _player.pause();
  }
  @override
  Future<void> stop() {
    _beginCommand();
    cacheFetcher?.current(null);
    return _player.stop();
  }
  @override
  Future<void> clear() async {
    final command = _beginCommand();
    cacheFetcher?.current(null);
    _track = null;
    await _player.stop();
    if (command == _command) await _player.clearAudioSources();
  }
  @override
  Future<void> seek(Duration position) => _seek(position);
  @override
  Future<void> skipTo(int index) => _seek(Duration.zero, index: index);

  Future<void> _seek(Duration position, {int? index}) async {
    final at = index ?? _player.currentIndex ?? 0;
    final target = _player.audioSources.elementAtOrNull(at);
    if ((target is QueuedAudioSource && (target.needsReopen || (target.blocked && !target.missing))) ||
        (_canRecover && _player.processingState == ProcessingState.loading)) {
      return _replace(at, position, play: _player.playing);
    }
    final command = _beginCommand();
    _track = null;
    await _player.seek(position, index: index);
    if (command == _command) _watchProgress();
  }

  Future<void> setVolume(double v) => _player.setVolume(v);

  @override
  Future<void> dispose() async {
    _beginCommand();
    await _subscriptions.cancel();
    await _player.dispose();
    _readers?.dispose();
    await _states.close();
    playingFromCache.dispose();
    preloadHome.dispose();
  }
}
