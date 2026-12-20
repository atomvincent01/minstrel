import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/cache/cache_fetcher.dart';
import 'package:minstrel/cache/cache_store.dart';
import 'package:minstrel/cache/flac_frames.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'cache_fetcher_test.dart' show item, mb;
import 'flac_frames_test.dart' show flacChunk, flacFirst, flacSecond;

void main() {
  const header = HomeProxy.timeSeekHeader;
  const middle = Duration(milliseconds: 200);
  const wait = Duration(seconds: 4);
  final pair = flacChunk([...flacFirst, ...flacSecond]);
  final requests = <String?>[];
  late HttpServer server;
  late CacheFetcher cache;
  late QueueEntry track;
  late String key;

  Future<void> start(Directory dir) async {
    final store = CacheStore(dir, space: () async => null)..budget = mb;
    await store.load();
    cache = CacheFetcher(store, HomeProxy())
      ..allowPreload = true
      ..current(track);
  }

  Future<void> stop() async {
    cache.close();
    await cache.saved.timeout(wait);
    await cache.proxy.close();
  }

  setUp(() async {
    requests.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final resource = DidlResource(
      uri: Uri.http('127.0.0.1:${server.port}', '/track.flac'),
      protocolInfo: const ProtocolInfo('http-get', '*', 'audio/flac', 'DLNA.ORG_OP=11'),
      duration: const Duration(milliseconds: 400),
      sampleFrequency: 48000,
    );
    track = QueueEntry(item(resource), resource);
    key = CacheStore.keyFor(resource.uri)!;
    await start(await Directory.systemTemp.createTemp('timed-flac-'));
  });

  tearDown(() async {
    await server.close(force: true);
    await stop();
    await cache.store.dir.delete(recursive: true);
  });

  void serve(Future<void> Function(HttpResponse, String?) send) {
    server.listen((request) async {
      expect(request.method, 'GET');
      expect(request.headers.value(HttpHeaders.rangeHeader), isNull);
      final seek = request.headers.value(header);
      requests.add(seek);
      request.response.headers
        ..contentType = ContentType('audio', 'flac')
        ..set(HttpHeaders.lastModifiedHeader, HttpDate.format(DateTime.utc(2026, 12, 1)));
      await send(request.response, seek);
    });
  }

  for (final (stalled, restart) in [(false, false), (true, false), (true, true)]) {
    test('a middle seek fills only the missing gap (stalled prefix: $stalled, restart: $restart)', () async {
      // Reverse the samples in the tail so a file assembled in arrival
      // order is distinguishable from the original recording.
      final frames = await scanFlac(Stream.value(pair)).toList();
      final second = frames.last.renumber(0);
      final tail = flacChunk([...second, ...frames.first.renumber(1)]);
      final gap = stalled ? 'npt=0.100-0.200' : 'npt=0.000-0.200';
      final filling = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      serve((response, seek) async {
        if (stalled && seek == 'npt=0.000-') {
          response.headers.set(header, 'npt=0.000-0.400/0.400');
          response.bufferOutput = false;
          response.add(flacChunk(flacFirst));
          await response.flush();
          return; // Stay open until the seek interrupts this response.
        } else if (seek == 'npt=0.200-') {
          response.headers.set(header, 'npt=0.200-0.400/0.400');
          response.add(tail);
        } else if (seek == gap) {
          if (!filling.isCompleted) {
            filling.complete();
            if (restart) return; // Closing the first cache interrupts the pending gap request.
          }
          await release.future;
          response.headers.set(header, '$gap/0.400');
          response.add(stalled ? flacChunk(second) : pair);
        } else {
          response.statusCode = HttpStatus.badRequest;
        }
        await response.close();
      });

      final first = stalled ? (await cache.open(track).timeout(wait))! : null;
      if (first != null) {
        final frame = await scanFlac(first.timed!.read(Duration.zero)).first.timeout(wait);
        expect(frame.bytes, flacFirst);
      }
      final transfer = (await cache.openAt(track, middle).timeout(wait))!;
      if (first != null) expect(transfer, same(first));
      final timed = transfer.timed!;
      final played = await scanFlac(timed.read(middle)).take(2).toList().timeout(wait);
      // Byte 10 is the left channel's low sample byte in these fixed vectors.
      expect(played.map((f) => f.bytes[10]), [2, 1]);
      await filling.future.timeout(wait);
      expect(cache.store.entry(key), isNull);
      var active = transfer;
      if (restart) {
        final dir = cache.store.dir;
        await stop();
        await start(dir);
        expect(cache.store.partial(key)?.timeSlices?.length, 2);
        active = (await cache.openAt(track, middle).timeout(wait))!;
      }
      final replay = await scanFlac(active.timed!.read(const Duration(milliseconds: 300))).first.timeout(wait);
      expect(replay.bytes, flacFirst);
      release.complete();
      expect(await active.kept.timeout(wait), isTrue);

      final copy = cache.store.fileOf(cache.store.entry(key)!);
      final saved = await scanFlac(copy.openRead()).toList();
      expect(saved.first.header.firstFrameOffset, 42);
      expect(saved.first.header.totalSamples, 19200);
      expect(saved.map((f) => f.startSample), [0, 4800, 9600, 14400]);
      expect(saved.map((f) => f.bytes[10]), [1, 2, 2, 1]);
      expect(cache.store.partial(key), isNull);
      expect(await cache.open(track), isNull);
      expect(requests, [if (stalled) 'npt=0.000-', 'npt=0.200-', gap, if (restart) gap]);
    }, timeout: const Timeout(Duration(seconds: 12)));
  }

  test('a server ignoring time seeks falls back to one ordinary GET', () async {
    serve((response, seek) async {
      response.add(seek == null ? pair : flacChunk(flacFirst));
      await response.close();
    });
    final transfer = (await cache.open(track).timeout(wait))!;
    expect(transfer.timed, isNull);
    expect(await transfer.kept.timeout(wait), isTrue);
    expect(await cache.store.fileOf(cache.store.entry(key)!).readAsBytes(), pair);
    expect(requests, ['npt=0.000-', null]);
  });
}
