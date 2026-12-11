import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/playback/audio_handler.dart';
import 'package:minstrel/playback/local_output.dart';
import 'package:minstrel/playback/output.dart';
import 'package:minstrel/playback/renderer_output.dart';
import 'package:minstrel/playback/renderer_recovery.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'library_fixtures.dart';

class _Output extends Fake implements Output {
  @override
  final String id;
  _Output(this.id);

  @override
  bool get isLocal => id == 'local';
  @override
  String get name => id;
  @override
  OutputState state = OutputState.idle;
  @override
  Stream<OutputState> get states => const Stream.empty();
  @override
  Future<List<ProtocolInfo>> sinks() async => ProtocolInfo.parseList('http-get:*:audio/flac:*');
  @override
  Future<void> setRepeat(QueueRepeat mode) async {}
  @override
  Future<void> clear() async {
    state = OutputState.idle;
  }
  @override
  Future<void> skipTo(int index) async {
    state = OutputState(index: index, playing: true);
  }

  int stops = 0;
  int releases = 0;
  int loads = 0;
  bool confirmationRequested = false;
  Future<void> Function()? onLoad;
  List<QueueEntry>? uploaded;
  @override
  Future<void> stop() async {
    stops++;
  }
  @override
  Future<void> dispose() async {
    releases++;
  }
  @override
  Future<void> load(List<QueueEntry> entries, int index,
      {Duration position = Duration.zero, bool play = true, bool shuffle = false,
      Duration Function()? handoffPosition}) async {
    uploaded = entries;
    loads++;
    confirmationRequested = handoffPosition != null;
    await onLoad?.call();
    state = OutputState(index: index, playing: play, position: handoffPosition?.call() ?? position);
  }
}

class _Phone extends _Output implements LocalOutput {
  _Phone() : super('local');
}

class _Device extends Fake implements MediaRenderer {
  @override
  String get udn => 'renderer';
  @override
  String get name => udn;
  @override
  final QueueStrategy strategy;
  _Device(this.strategy);
}

class _Registry extends Fake implements DeviceRegistry {
  final updates = StreamController<void>.broadcast();
  final refreshing = Completer<void>();
  MediaRenderer? device;
  @override
  Stream<void> get changes => updates.stream;
  @override
  MediaRenderer? renderer(String udn) => device;
  @override
  Future<void> refresh() => refreshing.future;
}

class _Renderer extends _Output implements RendererOutput {
  _Renderer({QueueStrategy strategy = QueueStrategy.wiim, this.states = const Stream.empty(), this.unreachable = false})
      : renderer = _Device(strategy), super('renderer');

  final bool unreachable;
  @override
  final Stream<OutputState> states;
  @override
  final MediaRenderer renderer;
  @override
  final connectionLost = ValueNotifier(false);
  @override
  void Function(List<QueueEntry>, int)? onOrderChanged;
  final reading = Completer<void>();
  final answer = Completer<List<QueueEntry>?>();
  bool? includeStopped;
  @override
  Future<List<QueueEntry>?> attach(List<QueueEntry> saved, {bool shuffle = false, bool? includeStopped}) {
    this.includeStopped = includeStopped;
    reading.complete();
    return unreachable ? Future.error(TimeoutException('queue')) : answer.future;
  }
}

void main() {
  final items = didl([track('a', 'Phone'), track('b', 'WiiM')]).cast<DidlItem>();
  final nativeQueue = [for (final item in items.reversed) QueueEntry(item, item.resources.first)];
  late _Phone phone;
  late MinstrelAudioHandler player;

  setUp(() {
    phone = _Phone();
    player = MinstrelAudioHandler(localOutput: phone);
  });
  tearDown(() => player.saveNow());

  for (final playing in [true, false]) {
    test('a paused phone follows a ${playing ? 'playing' : 'paused'} native WiiM queue without uploading', () async {
      await player.playItems([items.first], 0);
      phone.state = const OutputState(index: 0);
      final wiim = _Renderer()
        ..state = OutputState(index: 1, playing: playing, position: const Duration(seconds: 42))
        ..answer.complete(nativeQueue);
      await player.switchOutput(wiim);
      expect(wiim.uploaded, isNull);
      expect(player.queue.value.map((m) => m.title), ['WiiM', 'Phone']);
      expect(player.playbackState.value.queueIndex, 1);
      expect(player.playbackState.value.playing, playing);
      expect(player.mediaItem.value?.title, 'Phone');
      expect(player.positions.value, const Duration(seconds: 42));
    });
  }

  for (final native in [true, false]) {
    test('a playing phone hands off to a WiiM playing ${native ? 'its native queue' : 'HDMI'}', () async {
      const position = Duration(seconds: 19);
      await player.playItems(items, 1);
      phone.state = const OutputState(index: 1, playing: true, position: position);
      final wiim = _Renderer()..answer.complete(native ? nativeQueue : null);
      if (native) wiim.state = const OutputState(index: 0, playing: true);
      await player.switchOutput(wiim);
      expect(player.output, same(wiim));
      expect(phone.state.index, -1);
      expect(wiim.loads, 1);
      expect(wiim.confirmationRequested, isTrue);
      expect(wiim.uploaded!.map((entry) => entry.item.title), ['Phone', 'WiiM']);
      expect(wiim.state.index, 1);
      expect(wiim.state.position, position);
      expect(wiim.state.playing, isTrue);
    });
  }

  test('selecting a WiiM on an external input leaves a paused phone queue ready for Play', () async {
    const position = Duration(seconds: 19);
    await player.playItems(items, 1);
    phone.state = const OutputState(index: 1, position: position);
    final wiim = _Renderer()..answer.complete(null);
    await player.switchOutput(wiim);
    expect(player.output, same(wiim));
    expect(player.hasPendingQueue, isTrue);
    expect(player.playbackState.value.playing, isFalse);
    expect(player.mediaItem.value?.title, 'WiiM');
    expect(wiim.uploaded, isNull);
    expect(wiim.stops, 0);

    await player.play();
    expect(wiim.uploaded!.map((entry) => entry.item.title), ['Phone', 'WiiM']);
    expect(wiim.state.index, 1);
    expect(wiim.state.position, position);
    expect(wiim.state.playing, isTrue);
  });

  test('advancing between queue entries with the same stream URL updates the displayed title', () async {
    final statuses = StreamController<OutputState>(sync: true);
    addTearDown(statuses.close);
    final resource = items.first.resources.first;
    final wiim = _Renderer(states: statuses.stream)
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete([for (final item in items) QueueEntry(item, resource)]);
    await player.switchOutput(wiim);
    expect(player.mediaItem.value?.title, 'Phone');
    wiim.state = const OutputState(index: 1, playing: true);
    statuses.add(wiim.state);
    expect(player.playbackState.value.queueIndex, 1);
    expect(player.mediaItem.value?.id, resource.uri.toString());
    expect(player.mediaItem.value?.title, 'WiiM');
  });

  test('a playing phone queue transfers to an idle AVTransport output', () async {
    await player.playItems(items, 1);
    final out = _Renderer(strategy: QueueStrategy.avTransport);
    await player.switchOutput(out);
    expect(out.reading.isCompleted, isFalse);
    expect(out.uploaded!.map((e) => e.item.title), ['Phone', 'WiiM']);
    expect(out.state.index, 1);
  });

  test('an unreadable AVTransport output leaves the phone selected', () async {
    final out = _Renderer(strategy: QueueStrategy.avTransport, unreachable: true);
    await expectLater(player.switchOutput(out), throwsA(isA<TimeoutException>()));
    expect(player.output, same(phone));
    expect(out.releases, 1);
  });

  for (final playing in [true, false]) {
    test('a deferred WiiM selection uses the current queue of a ${playing ? 'playing' : 'paused'} phone', () async {
      await player.playItems(items, 1);
      final wiim = _Renderer(unreachable: true);
      await player.switchOutput(wiim);
      expect(player.output, same(phone));
      expect(player.pendingRenderer.value, same(wiim.renderer));
      expect(phone.state.playing, isTrue);
      expect(phone.state.index, 1);
      expect(player.hasPendingQueue, isFalse);
      expect(wiim.releases, 1);
      expect(wiim.uploaded, isNull);

      const position = Duration(seconds: 37);
      const afterUpload = Duration(seconds: 41);
      await player.playItems(items.reversed.toList(), 0);
      final fresh = _Renderer()..onLoad = () async {
        phone.state = const OutputState(index: 0, playing: true, position: afterUpload);
      };
      final retry = player.adopt(fresh);
      await fresh.reading.future;
      phone.state = OutputState(index: 0, playing: playing, position: position);
      fresh.answer.complete(null);
      expect(await retry, isTrue);
      expect(player.output, same(fresh));
      expect(player.pendingRenderer.value, isNull);
      expect(phone.state.index, -1);
      expect(player.hasPendingQueue, !playing);
      expect(player.queue.value.map((m) => m.title), ['WiiM', 'Phone']);
      expect(player.snapshot().index, 0);
      expect(player.snapshot().position, playing ? afterUpload : position);
      expect(fresh.state.playing, playing);
      expect(fresh.loads, playing ? 1 : 0);
      if (playing) {
        expect(fresh.confirmationRequested, isTrue);
        expect(fresh.uploaded!.map((e) => e.item.title), ['WiiM', 'Phone']);
      }
    });
  }

  test('a lost acknowledgement after a deferred WiiM start leaves the phone playing', () async {
    await player.playItems(items, 1);
    await player.switchOutput(_Renderer(unreachable: true));
    final sent = Completer<void>();
    final acknowledgement = Completer<void>();
    final fresh = _Renderer()
      ..answer.complete(null)
      ..onLoad = () {
        sent.complete();
        return acknowledgement.future;
      };
    final retry = player.adopt(fresh);
    await sent.future;
    expect(player.output, same(phone));
    expect(phone.state.playing, isTrue);
    acknowledgement.completeError(TimeoutException('PlayQueueWithIndex'));
    expect(await retry, isFalse);
    expect(phone.state.playing, isTrue);
    expect(phone.state.index, 1);
    expect(player.output, same(phone));
    expect(player.pendingRenderer.value, isNull);
    expect(fresh.loads, 1);
  });

  test('a fresh session for the same renderer adopts the new track and queue together', () async {
    final first = _Renderer()
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete(nativeQueue);
    await player.switchOutput(first);
    final fresh = _Renderer()
      ..state = const OutputState(index: 1, position: Duration(seconds: 17))
      ..answer.complete(nativeQueue.reversed.toList());
    expect(await player.adopt(fresh), isTrue);
    expect(player.output, same(fresh));
    expect(player.queue.value.map((m) => m.title), ['Phone', 'WiiM']);
    expect(player.mediaItem.value?.title, 'WiiM');
    expect(player.playbackState.value.queueIndex, 1);
    expect(player.positions.value, const Duration(seconds: 17));
    expect(first.stops, 0);
    expect(first.releases, 1);
    expect(fresh.uploaded, isNull);
  });

  test('ending a cold restore discards an outstanding read without stopping the renderer', () async {
    final wiim = _Renderer();
    player.restore(QueueSnapshot(outputId: wiim.id, entries: nativeQueue, index: 1, position: Duration.zero));
    expect(player.snapshot().outputId, wiim.id);
    final restoring = player.adopt(wiim);
    await wiim.reading.future;
    await player.dropOutput();
    wiim.answer.complete(nativeQueue);
    expect(await restoring, isFalse);
    expect(player.output, same(phone));
    expect(player.snapshot().outputId, phone.id);
    expect(player.hasPendingQueue, isTrue);
    expect(wiim.stops, 0);
    expect(wiim.uploaded, isNull);
    expect(wiim.releases, 1);
  });

  for (final manual in [true, false]) {
    test('${manual ? 'reselecting' : 'reconnecting to'} a WiiM on HDMI keeps its last queue ready for Play', () async {
      const position = Duration(seconds: 23);
      final first = _Renderer()
        ..state = const OutputState(index: 1, playing: true, position: position)
        ..answer.complete(nativeQueue);
      await player.switchOutput(first);

      final wiim = _Renderer()..answer.complete(null);
      if (manual) {
        await player.switchOutput(wiim);
      } else {
        expect(await player.adopt(wiim), isTrue);
      }
      expect(wiim.includeStopped, isTrue);
      expect(player.output, same(wiim));
      expect(player.hasPendingQueue, isTrue);
      expect(player.snapshot().index, 1);
      expect(player.snapshot().position, position);
      expect(player.queue.value.map((m) => m.title), ['WiiM', 'Phone']);
      expect(wiim.uploaded, isNull);
      expect(first.stops, 0);
      expect(first.releases, 1);
      final again = _Renderer()..answer.complete(null);
      expect(await player.adopt(again), isTrue);
      expect(again.includeStopped, isFalse);
      expect(player.hasPendingQueue, isTrue);
      expect(again.uploaded, isNull);
      await player.switchOutput(phone);
      expect(player.output, same(phone));
      expect(wiim.stops, 0);
      expect(again.stops, 0);
    });
  }

  test('a track selected during a read takes precedence over the old device status', () async {
    final first = _Renderer()
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete(nativeQueue);
    await player.switchOutput(first);
    final fresh = _Renderer();
    final reconnecting = player.adopt(fresh);
    await fresh.reading.future;
    await player.skipToQueueItem(1);
    fresh.answer.complete(nativeQueue);
    expect(await reconnecting, isFalse);
    expect(player.output, same(first));
    expect(player.snapshot().index, 1);
    expect(fresh.releases, 1);
  });

  for (final pending in [false, true]) {
    testWidgets('disconnecting an unreachable ${pending ? 'requested' : 'active'} WiiM cancels its retry', (tester) async {
      const state = OutputState(index: 1, playing: true, position: Duration(seconds: 23));
      final wiim = _Renderer(unreachable: pending);
      final registry = _Registry()..device = wiim.renderer;
      final recovery = RendererRecovery(registry, player)..start();
      if (pending) {
        await player.playItems(items, 1);
        phone.state = state;
      } else {
        wiim.state = state;
        wiim.answer.complete(nativeQueue);
      }
      await player.switchOutput(wiim);
      registry.device = null;
      registry.updates.add(null);
      await tester.pump();
      await tester.pump(const Duration(seconds: 29));
      expect(recovery.notice.value, isNull);
      expect(player.output, same(pending ? phone : wiim));
      await tester.pump(const Duration(seconds: 1));
      expect(recovery.notice.value, wiim.name);
      expect(player.snapshot().index, 1);
      await recovery.disconnect();
      expect(recovery.notice.value, isNull);
      expect(player.pendingRenderer.value, isNull);
      expect(player.output, same(phone));
      expect(player.snapshot().position, state.position);
      expect(player.hasPendingQueue, !pending);
      expect(phone.state.playing, pending);
      expect(wiim.stops, 0);
      registry.device = wiim.renderer;
      registry.refreshing.complete();
      await tester.pump(const Duration(seconds: 10));
      expect(player.output, same(phone));
      await registry.updates.close();
      player.saveNow();
    });
  }
}
