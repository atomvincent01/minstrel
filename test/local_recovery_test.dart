import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:minstrel/playback/local_output.dart';
import 'package:minstrel/playback/queued_audio_source.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

import 'library_fixtures.dart';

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
  Duration position = Duration.zero;
  @override
  Duration bufferedPosition = Duration.zero;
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
  Stream<Duration?> get durationStream => Stream.value(const Duration(minutes: 5));
  @override
  Stream<int?> get currentIndexStream => _events.map((_) => currentIndex);

  void report(ProcessingState state, {bool? active, Duration? at}) {
    position = at ?? position;
    _events.add(PlayerState(active ?? playing, state));
  }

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

  Future<(_Player, LocalOutput)> start(WidgetTester tester, {bool preload = true, bool loading = false}) async {
    final player = _Player();
    final output = LocalOutput(player: player)
      ..sourceFor = ((entry) => entry.resource)
      ..preloadClient = preload ? MockClient((_) async => throw StateError('Unexpected HTTP request')) : null;
    await output.load(entries, 1, position: loading ? resume : Duration.zero);
    await tester.pump();
    if (!loading) {
      player.report(ProcessingState.ready, at: resume);
      await tester.pump();
    }
    player.loads.clear();
    return (player, output);
  }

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
    final response = await remote.request();
    expect(await response.stream.expand((b) => b).toList(), [1, 2, 3]);
    player.report(ProcessingState.ready, at: resume);
    await tester.pump();
    await output.pause();
    cached = true;
    await tester.pump(const Duration(hours: 8));
    expect(player.loads, hasLength(1));
    await output.play();
    await tester.pump();
    expect(player.loads.last, (1, resume));
    expect(player.audioSources.last, isNot(same(remote)));
    for (var i = 1; i <= 30; i++) {
      player.report(ProcessingState.ready, at: resume + Duration(seconds: 5 * i));
      await tester.pump(const Duration(seconds: 5));
    }
    expect(player.loads, hasLength(2));
    await tester.runAsync(output.dispose);
  }, timeout: const Timeout(Duration(seconds: 15)));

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
    player.report(ProcessingState.ready, at: const Duration(seconds: 7));
    await tester.pump(const Duration(seconds: 3));
    expect(player.loads.single, (0, player.bufferedPosition));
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
    player.report(ProcessingState.idle);
    await tester.pump(const Duration(minutes: 2));
    expect(player.loads, isEmpty);
    await tester.runAsync(output.dispose);
  });
}
