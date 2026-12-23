import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:minstrel/cache/cache_fetcher.dart';
import 'package:minstrel/playback/keep_alive.dart';
import 'package:minstrel/playback/local_output.dart';
import 'package:minstrel/playback/queued_audio_source.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

import 'library_fixtures.dart';

class _Session extends Fake implements AudioSession {
  @override
  final PublishSubject<AudioInterruptionEvent> interruptionEventStream = PublishSubject();
  @override
  final PublishSubject<void> becomingNoisyEventStream = PublishSubject();

  _Session() {
    addTearDown(interruptionEventStream.close);
    addTearDown(becomingNoisyEventStream.close);
  }

  void interrupt(bool begin, AudioInterruptionType type) =>
      interruptionEventStream.add(AudioInterruptionEvent(begin, type));
}

class _IOSSession extends Fake implements AVAudioSession {
  @override
  final PublishSubject<AVAudioSessionInterruptionNotification> interruptionNotificationStream = PublishSubject();
  @override
  final PublishSubject<AVAudioSessionRouteChange> routeChangeStream = PublishSubject();
  Future<bool> otherAudio = Future.value(false);
  int checks = 0;

  _IOSSession() {
    addTearDown(interruptionNotificationStream.close);
    addTearDown(routeChangeStream.close);
  }

  @override
  Future<bool> get isOtherAudioPlaying {
    checks++;
    return otherAudio;
  }

  void interrupt(AVAudioSessionInterruptionType type, {bool suspended = false, bool resume = false}) {
    interruptionNotificationStream.add(AVAudioSessionInterruptionNotification(
      type: type,
      wasSuspended: suspended,
      options: resume ? AVAudioSessionInterruptionOptions.shouldResume : AVAudioSessionInterruptionOptions.none,
    ));
  }
}

class _Reserve extends Fake implements CacheFetcher {
  @override
  void current(QueueEntry? entry) {}
  @override
  Duration playbackReserve = Duration.zero;
}

class _Player extends Fake implements AudioPlayer {
  final _events = BehaviorSubject.seeded(PlayerState(false, ProcessingState.idle));
  final loads = <(int, Duration)>[];
  Completer<Duration?>? pending;
  bool offline = false;
  int plays = 0;
  int stops = 0;

  @override
  List<AudioSource> audioSources = [];
  @override
  int currentIndex = 0;
  @override
  int? nextIndex;
  @override
  Duration position = Duration.zero;
  Duration? nativePosition;
  @override
  PlaybackEvent get playbackEvent => PlaybackEvent(
        processingState: processingState,
        currentIndex: currentIndex,
        updatePosition: nativePosition ?? position,
        bufferedPosition: bufferedPosition,
        duration: duration,
      );
  @override
  Duration bufferedPosition = Duration.zero;
  @override
  Stream<Duration> get bufferedPositionStream => _events.map((_) => bufferedPosition);
  @override
  Stream<SequenceState> get sequenceStateStream => _events.map((_) => sequenceState);
  @override
  SequenceState get sequenceState => SequenceState(
        sequence: audioSources.cast<IndexedAudioSource>(),
        currentIndex: currentIndex,
        shuffleIndices: const [],
        shuffleModeEnabled: false,
        loopMode: LoopMode.off,
      );
  @override
  bool get playing => _events.value.playing;
  @override
  ProcessingState get processingState => _events.value.processingState;
  @override
  Stream<PlayerState> get playerStateStream => _events.stream;
  @override
  Stream<Duration> get positionStream => _events.map((_) => position);
  @override
  Duration? duration = const Duration(minutes: 5);
  @override
  Stream<Duration?> get durationStream => _events.map((_) => duration);
  @override
  Stream<int?> get currentIndexStream => _events.map((_) => currentIndex);

  void report(ProcessingState state, {bool? active, Duration? at}) {
    position = at ?? position;
    _events.add(PlayerState(active ?? playing, state));
  }

  @override
  Future<void> setLoopMode(LoopMode mode) async {}
  @override
  Future<Duration?> setAudioSource(AudioSource source, {bool preload = true, int? initialIndex,
      Duration? initialPosition}) => setAudioSources([source], preload: preload, initialIndex: initialIndex,
          initialPosition: initialPosition);

  @override
  Future<Duration?> setAudioSources(List<AudioSource> sources, {bool preload = true, int? initialIndex,
      Duration? initialPosition, ShuffleOrder? shuffleOrder}) async {
    audioSources = sources;
    currentIndex = initialIndex ?? 0;
    position = initialPosition ?? Duration.zero;
    loads.add((currentIndex, position));
    report(playing ? ProcessingState.loading : ProcessingState.idle);
    if (offline) {
      report(ProcessingState.idle, at: Duration.zero);
      throw PlayerException(0, 'Disconnected', currentIndex);
    }
    return await pending?.future;
  }

  @override
  Future<void> play() async {
    plays++;
    report(ProcessingState.loading, active: true);
  }
  @override
  Future<void> pause() async => report(processingState, active: false);
  @override
  Future<void> stop() async {
    stops++;
    report(ProcessingState.idle, active: false);
  }
  @override
  Future<void> seek(Duration? position, {int? index}) async {
    if (processingState == ProcessingState.loading) return;
    currentIndex = index ?? currentIndex;
    report(processingState, at: position);
  }
  @override
  Future<void> dispose() => _events.close();
}

void main() {
  const resume = Duration(seconds: 42);
  const grace = Duration(seconds: 8);
  final entries = [
    for (final item in didl([track('a', 'A'), track('b', 'B')]).whereType<DidlItem>())
      QueueEntry(item, item.resources.first),
  ];

  Future<Uri> cachedTrack(WidgetTester tester) async {
    final file = (await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('decoder-');
      return File('${dir.path}/track.flac').writeAsBytes([0, 1, 2]);
    }))!;
    addTearDown(() => file.parent.delete(recursive: true));
    return file.uri;
  }

  Future<(_Player, LocalOutput)> start(WidgetTester tester,
      {int index = 1, bool preload = true, bool loading = false, http.Client? client,
      AudioSession? session, Uri? cached}) async {
    final player = _Player();
    final output = LocalOutput(player: player, session: session)
      ..sourceFor = ((entry) => cached == null ? entry.resource : entry.resource.withUri(cached))
      ..preloadClient = preload ? client ?? MockClient((_) async => throw StateError('Unexpected HTTP request')) : null;
    await output.load(entries, index, position: loading ? resume : Duration.zero);
    await tester.pump();
    if (!loading) {
      player.report(ProcessingState.ready, at: resume);
      await tester.pump();
    }
    player.loads.clear();
    return (player, output);
  }

  group('iOS renderer session', () {
    late _IOSSession session;
    late _Player loop;
    late KeepAlive keepAlive;
    late bool connected;

    setUp(() async {
      session = _IOSSession();
      loop = _Player();
      connected = true;
      keepAlive = KeepAlive(() => connected, session: session, createPlayer: () => loop);
      keepAlive.update(active: true, playing: true);
      addTearDown(() => keepAlive.update(active: false, playing: false));
      await pumpEventQueue();
      loop.report(ProcessingState.ready);
      expect(keepAlive.playing, isTrue);
    });

    const began = AVAudioSessionInterruptionType.began;
    const ended = AVAudioSessionInterruptionType.ended;
    final routeLoss = AVAudioSessionRouteChange(reason: AVAudioSessionRouteChangeReason.oldDeviceUnavailable);

    test('losing headphones or Bluetooth leaves the network player session running', () async {
      session.routeChangeStream.add(routeLoss);
      await pumpEventQueue();
      expect(keepAlive.playing, isTrue);
      expect(loop.plays, 1);
      expect(session.checks, 0);
    });

    test('a delayed suspension restarts a stale playing loop once', () async {
      session.interrupt(began, suspended: true);
      await pumpEventQueue();
      loop.report(ProcessingState.ready);
      await keepAlive.recover();
      keepAlive.update(active: true, playing: true);
      expect(keepAlive.playing, isTrue);
      expect(loop.plays, 2);
      expect(session.checks, 1);
    });

    test('a suspension during a network loss waits for the renderer to return', () async {
      connected = false;
      session.interrupt(began, suspended: true);
      await pumpEventQueue();
      expect(loop.playing, isFalse);
      expect(session.checks, 0);
      connected = true;
      await keepAlive.recover();
      expect(loop.plays, 2);
    });

    for (final failed in [false, true]) {
      test('recovery waits if other audio is ${failed ? 'unknown' : 'playing'}', () async {
        await loop.pause();
        session.otherAudio = failed ? Future.error(PlatformException(code: 'unavailable')) : Future.value(true);
        await keepAlive.recover();
        expect(loop.plays, 1);
        session.otherAudio = Future.value(false);
        await keepAlive.recover();
        expect(loop.plays, 2);
      });
    }

    for (final resume in [false, true]) {
      test('an ordinary interruption respects shouldResume=$resume', () async {
        session.interrupt(began);
        await pumpEventQueue();
        await keepAlive.recover();
        expect(loop.playing, isFalse);
        keepAlive.update(active: true, playing: false);
        keepAlive.update(active: true, playing: true);
        expect(session.checks, 0, reason: 'The renderer cannot end an iOS interruption');
        session.interrupt(ended, resume: resume);
        await pumpEventQueue();
        await keepAlive.recover();
        expect(loop.playing, resume);
        expect(session.checks, resume ? 1 : 0);
      });
    }

    for (final change in ['pause', 'disconnect', 'release', 'interruption', 'unplug']) {
      final continues = change == 'unplug';
      test('$change during an audio check ${continues ? 'allows' : 'cancels'} recovery', () async {
        final pending = Completer<bool>();
        session.otherAudio = pending.future;
        session.interrupt(began, suspended: true);
        await pumpEventQueue();
        await keepAlive.recover();
        expect(loop.playing, isFalse);
        expect(session.checks, 1);
        switch (change) {
          case 'pause':
            keepAlive.update(active: true, playing: false);
          case 'disconnect':
            connected = false;
          case 'release':
            keepAlive.update(active: false, playing: false);
            expect(session.interruptionNotificationStream.hasListener, isFalse);
            expect(session.routeChangeStream.hasListener, isFalse);
          case 'interruption':
            session.interrupt(began);
          case 'unplug':
            session.routeChangeStream.add(routeLoss);
        }
        await pumpEventQueue();
        pending.complete(false);
        await pumpEventQueue();
        expect(loop.plays, continues ? 2 : 1);
      });
    }
  });

  const mobile = TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android});
  Future<Object?> nativeCall(String name, Object arguments) async {
    const channel = MethodChannel('org.minstrelplayer/cache');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final call = channel.codec.encodeMethodCall(MethodCall(name, arguments));
    final result = await messenger.handlePlatformMessage(channel.name, call, null);
    return channel.codec.decodeEnvelope(result!);
  }

  testWidgets('a later cache hit serves concurrent native ranges without a socket', (tester) async {
    final (player, output) = await start(tester, index: 0);
    final file = await cachedTrack(tester);
    output.sourceFor = (entry) => entry.resource.withUri(file);
    final source = player.audioSources.last as QueuedAudioSource;
    expect(source.uri.scheme, 'minstrel-cache');
    expect(source.uri.host, isEmpty);
    try {
      await tester.runAsync(() async {
        Future<Object?> open(String reader, int start, int end) => nativeCall('open', {
          'reader': reader, 'source': source.uri.pathSegments.last, 'start': start, 'end': end,
        });
        expect(await open('first', 0, 3), containsPair('length', 3));
        expect(await open('second', 1, 2), containsPair('offset', 1));
        await nativeCall('close', 'first');
        expect(await nativeCall('read', 'second'), [1]);
        expect(await nativeCall('read', 'second'), isNull);
        await nativeCall('close', 'second');
        await expectLater(nativeCall('read', 'first'), throwsA(isA<PlatformException>()));
      });
      expect(output.playingFromCache.value, isNull);
      player.currentIndex = 1;
      player.report(ProcessingState.buffering, at: player.duration);
      await tester.pump();
      player.report(ProcessingState.buffering, at: Duration.zero);
      await tester.pump();
      expect(output.playingFromCache.value, isTrue);
      await tester.pump(grace);
      expect(player.loads.single, (1, Duration.zero));
      expect((player.audioSources.last as UriAudioSource).uri, file);
      expect(output.cachedOrigin, entries.last.resource.uri);
    } finally {
      await tester.runAsync(output.dispose);
    }
  }, variant: mobile);

  testWidgets('Play during a stalled handoff reopens the completed file at the saved offset', (tester) async {
    final (player, output) = await start(tester);
    final file = await cachedTrack(tester);
    player.report(ProcessingState.buffering, at: Duration.zero);
    await tester.pump();
    output.sourceFor = (entry) => entry.resource.withUri(file);
    await output.play();
    await tester.pump();
    expect(player.loads.single, (1, resume));
    expect((player.audioSources.last as UriAudioSource).uri, file);
    expect(player.playing, isTrue);
    await output.pause();
    await tester.pump(const Duration(minutes: 1));
    expect(player.loads, hasLength(1));
    await tester.runAsync(output.dispose);
  }, variant: mobile);

  testWidgets('automatic retries keep the offset when the transfer became a file', (tester) async {
    final (player, output) = await start(tester);
    final file = await cachedTrack(tester);
    output.sourceFor = (entry) => entry.resource.withUri(file);
    player.report(ProcessingState.buffering, at: Duration.zero);
    await tester.pump(grace);
    expect(player.loads.single, (1, resume));
    expect((player.audioSources.last as UriAudioSource).uri, file);
    player.report(ProcessingState.buffering, at: Duration.zero);
    await tester.pump();
    await tester.pump(const Duration(seconds: 16));
    expect(player.loads, [(1, resume), (1, resume)]);
    await output.pause();
    await tester.runAsync(output.dispose);
  }, variant: mobile);

  testWidgets('an evicted queued file is resolved again before skipping', (tester) async {
    final (player, output) = await start(tester, index: 0, cached: await cachedTrack(tester));
    output.sourceFor = (e) => e.resource;
    await output.skipTo(1);
    await tester.pump();
    expect(player.loads.single, (1, Duration.zero));
    expect((player.audioSources.last as UriAudioSource).uri.scheme, 'minstrel-cache');
    expect(output.cachedOrigin, isNull);
    await tester.runAsync(output.dispose);
  }, variant: mobile);

  for (final preload in [false, true]) {
    testWidgets('a call resumes once at the last playable sample with preload $preload', (tester) async {
      final session = _Session();
      final (player, output) = await start(tester, session: session, preload: preload);
      final tail = player.duration! - const Duration(milliseconds: 200);
      player.nextIndex = 0;
      player.bufferedPosition = tail;
      player.nativePosition = tail;
      player.report(ProcessingState.ready, at: player.duration);
      await tester.pump();
      final ios = defaultTargetPlatform == TargetPlatform.iOS;
      session.interrupt(true, ios ? AudioInterruptionType.unknown : AudioInterruptionType.pause);
      await tester.pump();
      expect(player.playing, isFalse);
      player.report(preload ? ProcessingState.idle : ProcessingState.ready, at: Duration.zero);
      await tester.pump(const Duration(minutes: 2));
      expect(output.state.position, tail);
      expect(player.loads, isEmpty);
      session.interrupt(false, AudioInterruptionType.pause);
      session.interrupt(false, AudioInterruptionType.pause);
      await tester.pump();
      expect(player.loads.single, (1, tail));
      expect(player.plays, 2);
      await tester.runAsync(output.dispose);
      expect(session.interruptionEventStream.hasListener, isFalse);
      expect(session.becomingNoisyEventStream.hasListener, isFalse);
    }, variant: mobile);
  }

  testWidgets('two calls during cached playback preserve the offset and advance once at EOF', (tester) async {
    final session = _Session();
    final (player, output) = await start(tester, session: session, index: 0, cached: await cachedTrack(tester));
    player.nextIndex = 1;
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    Future<void> readCachedByte(int offset) async {
      final source = player.sequenceState.currentSource as QueuedAudioSource;
      final data = await tester.runAsync(() async {
        expect(source.uri.scheme, 'file');
        return File.fromUri(source.uri).openRead(offset, offset + 1).expand((bytes) => bytes).toList();
      });
      expect(data, [offset]);
      expect(output.playingFromCache.value, isTrue);
    }

    try {
      await readCachedByte(0);
      session.interrupt(true, AudioInterruptionType.unknown);
      await tester.pump();
      player.report(ProcessingState.ready, at: Duration.zero);
      session.interrupt(false, AudioInterruptionType.unknown);
      await tester.pump();
      expect(player.playing, isFalse);
      expect(output.state.position, resume);
      await output.play();
      await tester.pump();
      expect(player.loads.single, (0, resume));
      await readCachedByte(1);

      const later = Duration(minutes: 3);
      player.report(ProcessingState.ready, at: later);
      await tester.pump();
      session.interrupt(true, ios ? AudioInterruptionType.unknown : AudioInterruptionType.pause);
      await tester.pump();
      player.report(ProcessingState.idle, at: Duration.zero);
      session.interrupt(false, AudioInterruptionType.pause);
      await tester.pump();
      expect(player.playing, isTrue);
      expect(player.loads.last, (0, later));
      await readCachedByte(2);

      player.bufferedPosition = player.duration!;
      player.report(ProcessingState.ready, at: player.duration);
      await tester.pump();
      await tester.pump(grace);
      expect(player.currentIndex, 1);
      expect(player.position, Duration.zero);
      expect(player.loads, [(0, resume), (0, later)]);
    } finally {
      await tester.runAsync(output.dispose);
    }
  }, variant: mobile);

  testWidgets('a direct track after a call advances only when the native player reaches the end', (tester) async {
    final session = _Session();
    final (player, output) = await start(tester, session: session, preload: false, index: 0);
    player.nextIndex = 1;
    session.interrupt(true, AudioInterruptionType.pause);
    session.interrupt(false, AudioInterruptionType.pause);
    await tester.pump();
    expect(player.playing, isTrue);
    player.bufferedPosition = player.duration! - const Duration(milliseconds: 200);
    player.nativePosition = player.bufferedPosition;
    player.report(ProcessingState.ready, at: player.duration);
    await tester.pump();
    await tester.pump(grace);
    expect(player.currentIndex, 0);
    player.bufferedPosition = player.duration!;
    player.report(ProcessingState.ready);
    await tester.pump();
    await tester.pump(const Duration(seconds: 7));
    expect(player.currentIndex, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(player.currentIndex, 1);
    expect(player.position, Duration.zero);
    expect(player.loads, isEmpty);
    await tester.runAsync(output.dispose);
  });

  testWidgets('disconnect while reopening an interrupted queue cancels the pending start', (tester) async {
    final session = _Session();
    final (player, output) = await start(tester, session: session);
    session.interrupt(true, AudioInterruptionType.pause);
    await tester.pump();
    final pending = player.pending = Completer<Duration?>();
    player.report(ProcessingState.idle, at: Duration.zero);
    session.interrupt(false, AudioInterruptionType.pause);
    await tester.pump();
    expect(player.loads.single, (1, resume));
    output.cancelAutoResume();
    pending.complete(null);
    await tester.pump();
    expect(player.playing, isFalse);
    expect(player.plays, 1);
    await tester.runAsync(output.dispose);
  });

  testWidgets('losing an iOS speaker pauses the cached track without restarting it on the phone', (tester) async {
    final session = _Session();
    final (player, output) = await start(tester, session: session, preload: false, cached: await cachedTrack(tester));
    final queue = player.audioSources;
    session.becomingNoisyEventStream.add(null);
    await tester.pump(grace);
    expect(player.playing, isFalse);
    expect(output.state.position, resume);
    expect(output.playingFromCache.value, isTrue);
    expect(player.plays, 1);
    await output.play();
    await tester.pump();
    expect(player.audioSources, same(queue));
    expect(player.currentIndex, 1);
    expect(player.position, resume);
    expect(player.loads, isEmpty);
    expect(player.plays, 2);
    await tester.runAsync(output.dispose);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS}));

  testWidgets('iOS without shouldResume waits for Play and keeps the offset through a decoder reset', (tester) async {
    final session = _Session();
    final (player, output) = await start(tester, session: session, preload: false);
    session.interrupt(true, AudioInterruptionType.unknown);
    await tester.pump();
    player.report(ProcessingState.ready, at: Duration.zero);
    session.interrupt(false, AudioInterruptionType.unknown);
    session.interrupt(false, AudioInterruptionType.pause);
    await tester.pump();
    expect(player.playing, isFalse);
    expect(output.state.position, resume);
    await output.play();
    expect(player.loads.single, (1, resume));
    await tester.runAsync(output.dispose);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS}));

  for (final action in ['already paused', 'pause', 'stop', 'disconnect', 'unplug', 'permanent loss', 'skip']) {
    testWidgets('a focus gain cannot override $action', (tester) async {
      final session = _Session();
      final (player, output) = await start(tester, session: session);
      session.interrupt(true, AudioInterruptionType.duck);
      session.interrupt(false, AudioInterruptionType.duck);
      await tester.pump();
      expect(player.playing, isTrue);
      if (action == 'already paused') await output.pause();
      session.interrupt(true, AudioInterruptionType.pause);
      await tester.pump();
      expect(player.playing, isFalse);
      switch (action) {
        case 'pause': await output.pause();
        case 'stop': await output.stop();
        case 'disconnect': output.cancelAutoResume();
        case 'unplug': session.becomingNoisyEventStream.add(null);
        case 'permanent loss': session.interrupt(true, AudioInterruptionType.unknown);
        case 'skip': await output.skipTo(0);
      }
      await tester.pump();
      session.interrupt(false, AudioInterruptionType.pause);
      await tester.pump();
      expect(player.playing, isFalse);
      expect(player.plays, 1);
      expect(player.loads, isEmpty);
      await tester.runAsync(output.dispose);
    }, variant: const TargetPlatformVariant({TargetPlatform.android}));
  }

  testWidgets('reserve follows playback even when the preload window is unchanged', (tester) async {
    final (player, output) = await start(tester);
    final cache = _Reserve();
    output.cacheFetcher = cache;
    player.bufferedPosition = const Duration(seconds: 30);
    await player.seek(Duration.zero, index: 0);
    await tester.pump();
    final windows = <List<QueueEntry>>[];
    final sub = output.upcoming(3).listen(windows.add);
    await tester.pump();
    expect(cache.playbackReserve, const Duration(seconds: 30));
    player.report(ProcessingState.ready, at: const Duration(seconds: 5));
    await tester.pump();
    expect(cache.playbackReserve, const Duration(seconds: 25));
    expect(windows.single, [entries[1]]);
    await output.pause();
    await tester.pump();
    expect(cache.playbackReserve, Duration.zero);
    expect(windows.last, isEmpty);
    await tester.runAsync(sub.cancel);
    await tester.runAsync(output.dispose);
  }, timeout: const Timeout(Duration(seconds: 10)));

  testWidgets('a slow first load gets 30 seconds even at a saved position', (tester) async {
    final (player, output) = await start(tester, loading: true);
    await tester.pump(grace);
    player.report(ProcessingState.buffering);
    await tester.pump();
    await tester.pump(const Duration(seconds: 21));
    expect(player.loads, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(player.loads.single, (1, resume));
    await tester.runAsync(output.dispose);
  });

  testWidgets('progress during startup switches to the shorter stall deadline', (tester) async {
    final (player, output) = await start(tester, loading: true);
    await tester.pump(const Duration(seconds: 26));
    expect(player.loads, isEmpty);
    const later = Duration(seconds: 43);
    player.report(ProcessingState.ready, at: later);
    await tester.pump();
    await tester.pump(const Duration(seconds: 7));
    expect(player.loads, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(player.loads.single, (1, later));
    await tester.runAsync(output.dispose);
  });

  testWidgets('skipping during startup gets a fresh deadline and pause cancels it', (tester) async {
    final (player, output) = await start(tester, loading: true);
    await tester.pump(const Duration(seconds: 25));
    await output.skipTo(0);
    await tester.pump();
    await tester.pump(const Duration(seconds: 29));
    expect(player.loads.single, (0, Duration.zero));
    await output.pause();
    await tester.pump(const Duration(minutes: 1));
    expect(player.loads.single, (0, Duration.zero));
    expect(player.playing, isFalse);
    await tester.runAsync(output.dispose);
  });

  testWidgets('after parking, resume uses a newly cached copy before a second outage', (tester) async {
    final player = _Player();
    var cached = false;
    final output = LocalOutput(player: player)
      ..sourceFor = ((entry) => cached ? entry.resource.withUri(Uri.file('/music/kept.flac')) : entry.resource)
      ..preloadClient = MockClient((_) async => http.Response.bytes([1, 2, 3], 200));
    await output.load(entries, 1, position: resume);
    await tester.pump();
    final remote = player.audioSources.last as QueuedAudioSource;
    expect(output.playingFromCache.value, isNull);
    final response = await remote.request();
    expect(await response.stream.expand((b) => b).toList(), [1, 2, 3]);
    expect(output.playingFromCache.value, isFalse);
    player.report(ProcessingState.ready, at: resume - const Duration(seconds: 1));
    await tester.pump();
    await output.pause();
    player.report(ProcessingState.ready, at: resume);
    await tester.pump();
    expect(output.state.position, resume);
    player.report(ProcessingState.idle, at: Duration.zero);
    cached = true;
    await tester.pump(const Duration(hours: 8));
    expect(player.loads, hasLength(1));
    await output.play();
    await tester.pump();
    expect(player.loads.last, (1, resume));
    expect(player.audioSources.last, isNot(same(remote)));
    expect((player.audioSources.last as UriAudioSource).uri, Uri.file('/music/kept.flac'));
    expect(output.playingFromCache.value, isTrue);
    for (var i = 1; i <= 30; i++) {
      player.report(ProcessingState.ready, at: resume + Duration(seconds: 5 * i));
      await tester.pump(const Duration(seconds: 5));
    }
    expect(player.loads, hasLength(2));
    await tester.runAsync(output.dispose);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('a prepared track only supplies its source label when it becomes current', (tester) async {
    final client = MockClient((_) async => http.Response.bytes([1], 200));
    final (player, output) = await start(tester, client: client);
    final prepared = player.audioSources.first as QueuedAudioSource;
    final old = player.audioSources.last as QueuedAudioSource;
    await (await prepared.request()).stream.drain<void>();
    expect(output.playingFromCache.value, isNull);
    await output.skipTo(0);
    await tester.pump();
    expect(output.playingFromCache.value, isFalse);
    await output.load(entries, 1);
    await tester.pump();
    await (await old.request()).stream.drain<void>();
    expect(output.playingFromCache.value, isNull);
    await tester.runAsync(output.dispose);
  });

  testWidgets('only active Launchpad tracks with preloading on supply a home for the source label', (tester) async {
    final client = MockClient((_) async => http.Response.bytes([1], 200));
    final (player, output) = await start(tester, client: client);
    expect(output.preloadHome.value, isNull);
    await output.load([
      for (final home in ['first', 'second'])
        QueueEntry(entries.first.item, entries.first.resource.withUri(
            Uri.parse('http://127.0.0.1:47380/h/$home/u/192.168.1.9:9790/song.flac'))),
      entries.last,
    ], 0);
    player.report(ProcessingState.ready);
    await tester.pump();
    for (final source in player.audioSources.cast<QueuedAudioSource>()) {
      await (await source.request()).stream.drain<void>();
    }
    expect(output.playingFromCache.value, isFalse);
    expect(output.preloadHome.value, 'first');
    await output.seek(resume);
    await tester.pump();
    expect(output.preloadHome.value, 'first');
    output.preloadClient = null;
    expect(output.preloadHome.value, isNull);
    output.preloadClient = client;
    expect(output.preloadHome.value, 'first');
    await output.pause();
    await tester.pump();
    expect(output.preloadHome.value, isNull);
    player.report(ProcessingState.ready, active: true);
    await tester.pump();
    expect(output.preloadHome.value, 'first');
    await output.skipTo(1);
    await tester.pump();
    expect(output.playingFromCache.value, isFalse);
    expect(output.preloadHome.value, 'second');
    await output.skipTo(2);
    await tester.pump();
    expect(output.preloadHome.value, isNull);
    await tester.runAsync(output.dispose);
  });

  testWidgets('a 404 without confirmation from the media server still allows recovery', (tester) async {
    final client = MockClient((_) async => http.Response('', 404));
    final (player, output) = await start(tester, client: client);
    final current = player.audioSources.last as QueuedAudioSource;
    // The HTTP client's cancelled response stream completes on the real event loop.
    await tester.runAsync(() async {
      await expectLater(current.request().timeout(const Duration(seconds: 4)), throwsA(isA<HttpException>()));
    });
    player.report(ProcessingState.idle, at: Duration.zero);
    await tester.pump();
    expect(output.state.buffering, isTrue);
    await tester.pump(grace);
    expect(player.loads.single, (1, resume));
    await tester.runAsync(output.dispose);
  });

  testWidgets('repeated bad direct responses stop the watchdog until explicit play', (tester) async {
    var count = 0;
    final client = MockClient((_) async => http.Response('', ++count <= 4 ? 503 : 404));
    final (player, output) = await start(tester, client: client);
    final current = player.audioSources.last as QueuedAudioSource;
    await tester.runAsync(() async {
      for (var i = 0; i < 8; i++) {
        await expectLater(current.request().timeout(const Duration(seconds: 4)), throwsA(isA<HttpException>()));
      }
    });
    expect(count, 7);
    expect(output.state.error, 'Track unavailable');
    await tester.pump(const Duration(minutes: 2));
    expect(player.loads, isEmpty);
    await output.play();
    await tester.pump();
    expect(current.blocked, isFalse);
    expect(player.loads.single, (1, resume));
    await tester.runAsync(output.dispose);
  });

  testWidgets('a complete local file that stalls repeatedly stops reloading', (tester) async {
    final player = _Player();
    final output = LocalOutput(player: player)
      ..preloadClient = MockClient((_) => throw StateError('Unexpected HTTP request'));
    final cached = await cachedTrack(tester);
    try {
      output.sourceFor = (entry) => entry.resource.withUri(cached);
      await output.load(entries, 1);
      await tester.pump();
      final current = player.audioSources.last as QueuedAudioSource;
      expect(current.uri, cached);
      await tester.pump(grace);
      expect(player.loads, hasLength(2));
      for (final seconds in [16, 32, 60]) {
        await tester.pump(Duration(seconds: seconds));
      }
      expect(player.loads, hasLength(3));
      expect(output.state.error, 'Track unavailable');
      await output.play();
      await tester.pump();
      expect(player.loads, hasLength(4));
      expect(output.playingFromCache.value, isTrue);
    } finally {
      await tester.runAsync(output.dispose);
    }
  });

  testWidgets('retries survive repeated gaps of 30 seconds, two minutes and ten minutes', (tester) async {
    final (player, output) = await start(tester);
    var position = resume;
    for (final gap in [30, 120, 600]) {
      player.offline = true;
      player.report(ProcessingState.buffering, at: position);
      await tester.pump();
      await tester.pump(Duration(seconds: gap));
      expect(player.loads, isNotEmpty);
      expect(player.loads, everyElement((1, position)));
      player.loads.clear();
      player.offline = false;
      await tester.pump(const Duration(seconds: 32));
      expect(player.loads, contains((1, position)));
      position += const Duration(seconds: 10);
      player.report(ProcessingState.ready, at: position);
      await tester.pump();
      player.loads.clear();
    }
    await tester.runAsync(output.dispose);
  });

  testWidgets('a prolonged outage backs off, preserves the playlist and offset, and resets on progress', (tester) async {
    final (player, output) = await start(tester);
    final queue = List.of(player.audioSources);
    player.offline = true;
    player.report(ProcessingState.buffering);
    await tester.pump();
    for (final seconds in [8, 16, 32, 32, 32]) {
      await tester.pump(Duration(seconds: seconds - 1));
      expect(player.loads, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      expect(player.loads.single, (1, resume));
      expect(player.audioSources, queue);
      expect(output.state.buffering, isTrue);
      expect(output.state.position, resume);
      player.loads.clear();
    }
    player.offline = false;
    const later = Duration(seconds: 54);
    player.report(ProcessingState.ready, at: later);
    await tester.pump();
    await tester.pump(grace);
    expect(player.loads.single, (1, later));
    expect(player.plays, 1);
    await tester.runAsync(output.dispose);
  });

  testWidgets('progress and gapless transitions reset the deadline but an exhausted buffer does not', (tester) async {
    final (player, output) = await start(tester);
    for (final seconds in [43, 47, 51]) {
      player.report(ProcessingState.ready, at: Duration(seconds: seconds));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
    }
    player.currentIndex = 0;
    player.bufferedPosition = const Duration(seconds: 2);
    player.report(ProcessingState.ready, at: player.bufferedPosition);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(player.loads, isEmpty);
    player.nativePosition = player.bufferedPosition;
    player.report(ProcessingState.ready, at: const Duration(seconds: 7));
    await tester.pump(const Duration(seconds: 3));
    expect(player.loads.single, (0, player.bufferedPosition));
    await tester.runAsync(output.dispose);
  });

  testWidgets('a stale buffer after resume cannot rewind playback or trigger a reload during progress', (tester) async {
    final (player, output) = await start(tester);
    player.bufferedPosition = const Duration(seconds: 5);
    for (final seconds in [47, 52, 57]) {
      player.report(ProcessingState.ready, at: Duration(seconds: seconds));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      expect(player.loads, isEmpty);
    }
    await tester.pump(const Duration(seconds: 3));
    expect(player.loads.single, (1, const Duration(seconds: 57)));
    await tester.runAsync(output.dispose);
  });

  for (final (index, next) in [(0, 1), (1, 0), (1, 1), (1, null)]) {
    testWidgets('a stalled track at EOF follows the native order ($index to $next) without replaying the tail', (tester) async {
      final (player, output) = await start(tester, index: index);
      player.nextIndex = next;
      player.bufferedPosition = index == 0 ? player.duration! : resume;
      if (index == 0) player.nativePosition = resume;
      player.report(ProcessingState.ready, at: player.duration);
      await tester.pump();
      await tester.pump(const Duration(seconds: 7));
      expect(player.position, player.duration);
      expect(player.playing, isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(player.loads, isEmpty);
      expect(output.state.completed, next == null);
      expect(player.playing, next != null);
      if (next == null) {
        await tester.pump(const Duration(minutes: 1));
        expect(player.loads, isEmpty);
        await output.play();
        await tester.pump();
      }
      expect(player.currentIndex, next ?? 0);
      expect(player.position, Duration.zero);
      await tester.runAsync(output.dispose);
    });
  }

  testWidgets('an extrapolated clock at 0:00 cannot skip an unbuffered tail', (tester) async {
    final (player, output) = await start(tester);
    player.nextIndex = 0;
    player.bufferedPosition = player.duration! - const Duration(milliseconds: 200);
    player.nativePosition = player.bufferedPosition;
    player.report(ProcessingState.ready, at: player.duration);
    await tester.pump();
    await tester.pump(grace);
    expect(player.loads.single, (1, player.bufferedPosition));
    await tester.runAsync(output.dispose);
  });

  testWidgets('play after a native completion in the middle of the queue keeps the next track', (tester) async {
    final (player, output) = await start(tester, index: 0);
    player.nextIndex = 1;
    player.report(ProcessingState.completed, at: player.duration);
    await tester.pump();
    await output.play();
    expect(player.currentIndex, 1);
    expect(player.position, Duration.zero);
    await tester.runAsync(output.dispose);
  });

  testWidgets('a hung native load is interrupted once and late completion cannot restart playback', (tester) async {
    final (player, output) = await start(tester);
    final hung = player.pending = Completer<Duration?>();
    await tester.pump(grace);
    expect(player.loads.single, (1, resume));
    expect(player.stops, 0);
    await tester.pump(grace);
    expect(player.stops, 1);
    expect(player.plays, 2);
    await output.pause();
    hung.complete(null);
    await tester.pump(const Duration(minutes: 2));
    expect(player.playing, isFalse);
    expect(player.loads, hasLength(1));
    await tester.runAsync(output.dispose);
  });

  for (final action in ['pause', 'stop', 'interrupt', 'complete', 'disable', 'replace', 'dispose']) {
    testWidgets('$action cancels a pending retry even if the native call hangs', (tester) async {
      final (player, output) = await start(tester);
      final hung = player.pending = Completer<Duration?>();
      await tester.pump(grace);
      player.pending = null;
      switch (action) {
        case 'pause': await output.pause();
        case 'stop': await output.stop();
        case 'interrupt': await player.pause();
        case 'complete': player.report(ProcessingState.completed);
        case 'disable': output.preloadClient = null;
        case 'replace':
          await output.load(entries.reversed.toList(), 0);
          await output.pause();
        case 'dispose': await tester.runAsync(output.dispose);
      }
      await tester.pump();
      await tester.pump(const Duration(minutes: 2));
      hung.complete(null);
      await tester.pump();
      expect(player.plays, action == 'replace' ? 2 : 1);
      expect(player.stops, action == 'stop' || action == 'replace' ? 1 : 0);
      expect(player.loads.length, action == 'replace' ? 2 : 1);
      if (action != 'dispose') await tester.runAsync(output.dispose);
    });
  }

  testWidgets('skip while loading and a backwards seek supersede the old offset', (tester) async {
    final (player, output) = await start(tester);
    final hung = player.pending = Completer<Duration?>();
    await tester.pump(grace);
    player.pending = null;
    await output.skipTo(0);
    hung.complete(null);
    player.report(ProcessingState.ready, at: resume);
    await tester.pump();
    await output.seek(const Duration(seconds: 3));
    player.report(ProcessingState.buffering);
    await tester.pump();
    await tester.pump(grace);
    expect(player.loads, [(1, resume), (0, Duration.zero), (0, const Duration(seconds: 3))]);
    await tester.runAsync(output.dispose);
  });

  testWidgets('pause during an idle outage retains the last position until an explicit play', (tester) async {
    final (player, output) = await start(tester);
    player.report(ProcessingState.idle, at: Duration.zero);
    await tester.pump();
    await output.pause();
    await tester.pump(const Duration(minutes: 2));
    expect(player.loads, isEmpty);
    await output.play();
    expect(player.loads.single, (1, resume));
    expect(player.playing, isTrue);
    await tester.runAsync(output.dispose);
  });

  testWidgets('native sources remain untouched with preloading off', (tester) async {
    final (player, output) = await start(tester, preload: false);
    expect(output.playingFromCache.value, isFalse);
    player.report(ProcessingState.idle);
    await tester.pump(const Duration(minutes: 2));
    expect(player.loads, isEmpty);
    output.sourceFor = (entry) => entry.resource.withUri(Uri.file('/music/kept.flac'));
    await output.load(entries, 1);
    await tester.pump();
    expect(output.playingFromCache.value, isTrue);
    await tester.runAsync(output.dispose);
  });
}
