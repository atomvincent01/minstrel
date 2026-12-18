import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/playback/local_output.dart';
import 'package:minstrel/playback/output.dart';
import 'package:minstrel/playback/queued_audio_source.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'library_fixtures.dart';

void main() {
  final entries = [
    for (final item in didl([for (final id in ['a', 'b', 'c', 'd']) track(id, id)]).whereType<DidlItem>())
      QueueEntry(item, item.resources.first),
  ];
  final client = MockClient((req) async => throw StateError('Unexpected HTTP request: ${req.url}'));
  final sources = [for (final e in entries) QueuedAudioSource(e, (e) => e.resource, client)];

  List<QueueEntry> window({
    int index = 0,
    int count = 3,
    LoopMode loop = LoopMode.off,
    bool playing = true,
    bool buffering = false,
    int position = 0,
    int buffered = 20,
    int duration = 180,
    List<IndexedAudioSource>? order,
  }) => LocalOutput.preloadWindow(
    SequenceState(
      sequence: order ?? sources,
      currentIndex: index,
      shuffleIndices: List.generate((order ?? sources).length, (index) => index),
      shuffleModeEnabled: false,
      loopMode: loop,
    ),
    OutputState(
      index: index,
      playing: playing,
      buffering: buffering,
      position: Duration(seconds: position),
      duration: Duration(seconds: duration),
    ),
    Duration(seconds: buffered),
    count,
  );

  test('follows the actual sequence across skips, shuffle and repeat', () {
    expect(window(order: [sources.first]), isEmpty);
    expect(window(order: [sources.first], loop: LoopMode.all), isEmpty);
    expect(window(count: 0), isEmpty);
    expect(window(count: 1), [entries[1]]);
    expect(window(index: 2), [entries[3]]);
    expect(window(order: sources.reversed.toList(), count: 2), [entries[2], entries[1]]);
    expect(window(index: 2, loop: LoopMode.all), [entries[3], entries[0], entries[1]]);
    expect(window(loop: LoopMode.one), isEmpty);
    expect(window(index: 3), isEmpty);
  });

  test('yields on pause, buffering or a seek into a thin buffer', () {
    expect(window(playing: false), isEmpty);
    expect(window(buffering: true), isEmpty);
    expect(window(position: 16), isEmpty);
    expect(window(position: 16, buffered: 30), entries.skip(1));
    expect(window(position: 16, duration: 20), entries.skip(1));
  });

  for (final cellular in [false, true]) {
    test('waits for the network and honors cellular opt-in ($cellular)', () async {
      final network = StreamController<String>();
      final windows = AppServices.preloadOnNetwork(Stream.value(entries), network.stream, cellular: cellular);
      final observed = windows.toList();
      for (final name in ['unknown', 'wifi', 'cellular', 'offline']) {
        network.add(name);
      }
      await network.close();
      expect(await observed, [[], entries, cellular ? entries : [], []]);
    });
  }

  test('a copy arriving after queue load serves the first read and seeks offline', () async {
    final dir = await Directory.systemTemp.createTemp('minstrel-queued-source');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/late.flac');
    final source = QueuedAudioSource(entries[1], (e) {
      return file.existsSync() ? e.resource.withUri(file.uri) : e.resource;
    }, client);
    await file.writeAsBytes([1, 2, 3, 4]);
    final full = await source.request();
    expect(source.cachedOrigin, entries[1].resource.uri);
    expect(await full.stream.expand((b) => b).toList(), [1, 2, 3, 4]);
    final seek = await source.request(1, 3);
    expect(seek.sourceLength, 4);
    expect(seek.offset, 1);
    expect(seek.contentLength, 2);
    expect(await seek.stream.expand((b) => b).toList(), [2, 3]);
  });

  test('a direct 416 retries once without Range and accepts the full response', () async {
    final ranges = <String?>[];
    final source = QueuedAudioSource(entries[0], (e) => e.resource, MockClient((req) async {
      ranges.add(req.headers['range']);
      if (ranges.length == 1) return http.Response('', 416);
      return http.Response.bytes([1, 2, 3], 200);
    }));
    final response = await source.request(1, 3);
    expect(response.offset, isNull);
    expect(source.playingFromCache, isFalse);
    expect(await response.stream.expand((b) => b).toList(), [1, 2, 3]);
    expect(ranges, ['bytes=1-2', null]);
  });

  test('a cache miss forwards byte ranges and the actual response type', () async {
    final source = QueuedAudioSource(entries[0], (e) => e.resource, MockClient((req) async {
      expect(req.url, entries.first.resource.uri);
      expect(req.headers['range'], 'bytes=1-2');
      return http.Response.bytes([2, 3], 206, headers: {'content-range': 'bytes 1-2/4', 'content-type': 'audio/aac'});
    }));
    final response = await source.request(1, 3);
    expect(response.sourceLength, 4);
    expect(response.offset, 1);
    expect(response.contentType, 'audio/aac');
    expect(await response.stream.expand((b) => b).toList(), [2, 3]);
  });
}
