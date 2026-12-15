import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/cache/background_downloads.dart';
import 'package:minstrel/cache/cache_fetcher.dart';
import 'package:minstrel/cache/cache_store.dart';
import 'package:minstrel/cache/progressive_download.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'cache_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.minstrelplayer/backgroundDownloads');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late BackgroundDownloads downloads;
  late List<bool> requests;
  late List<bool> changes;
  Future<bool> Function(bool)? respond;

  setUp(() {
    requests = [];
    changes = [];
    respond = null;
    messenger.setMockMethodCallHandler(channel, (call) {
      // Timer-driven requests may arrive during tester.pump().
      if (call.method != 'setActive') throw StateError('Unexpected method: ${call.method}');
      final start = call.arguments as bool;
      requests.add(start);
      return respond?.call(start) ?? Future.value(start);
    });
    downloads = BackgroundDownloads();
    downloads.addListener(() => changes.add(downloads.value));
  });

  tearDown(() {
    downloads.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> expire() async {
    final message = channel.codec.encodeMethodCall(const MethodCall('expired'));
    await messenger.handlePlatformMessage(channel.name, message, null);
  }

  group('satellite handoff', () {
    final route = SatelliteDownload(Uri.https('relay.example', '/u/192.168.1.9:9790/music'),
        Uint8List.fromList([7, 9]), {'authorization': 'Bearer paired'});
    late Directory dir;
    late ProgressiveDownload writer;
    late Map<String, String> response;
    late List<int> suffix;
    late List<String> calls;
    Completer<void>? hold;
    late Completer<void> started;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('minstrel-range-');
      writer = ProgressiveDownload(Uri.parse('http://127.0.0.1:47380/h/home/u/192.168.1.9:9790/music'),
          File('${dir.path}/partial-42'), 1024, background: downloads);
      await writer.file.writeAsBytes([1, 2, 3]);
      writer.part
        ..record(0, 3)
        ..length = 6
        ..mimeType = 'audio/flac'
        ..tag = '"same"';
      calls = [];
      started = Completer<void>();
      hold = null;
      suffix = [4, 5, 6];
      response = {'content-range': 'bytes 3-5/6', 'etag': '"same"', 'content-type': 'audio/flac'};
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setActive') return call.arguments;
        calls.add(call.method);
        final path = '${writer.file.path}.range';
        if (call.method == 'rangeConsumed') {
          expect(call.arguments, path);
          return null;
        }
        if (call.method == 'cancelRange') {
          expect(call.arguments, path);
          hold?.complete();
          return null;
        }
        final args = call.arguments as Map;
        expect(args['file'], path);
        expect(args['certificate'], route.certificate);
        expect(args['url'], route.url.toString());
        expect(args['cellular'], isFalse);
        expect(args['length'], 3);
        final headers = args['headers'] as Map;
        expect(headers['range'], 'bytes=3-5');
        expect(headers['if-range'], '"same"');
        expect(headers['authorization'], 'Bearer paired');
        started.complete();
        await hold?.future;
        await File(path).writeAsBytes(suffix);
        return response;
      });
      downloads.setRoute(paused: true, cellular: false);
      downloads.update(enabled: true, hasWork: true);
      await Future<void>.delayed(Duration.zero);
      expect(downloads.canTransfer, isTrue);
    });

    tearDown(() async {
      writer.cancel();
      await dir.delete(recursive: true);
    });

    test('only the missing bytes enter the existing writer and its SHA-256 check', () async {
      writer.part.digest = sha256.convert([1, 2, 3, 4, 5, 6]).toString();
      expect(await writer.write(satellite: (_) => route), isTrue);
      expect(await writer.file.readAsBytes(), [1, 2, 3, 4, 5, 6]);
      expect(calls, ['fetchRange']);
      expect(await dir.list().length, 1);
    });

    test('iOS expiry during a native transfer still adopts the completed preload', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final store = CacheStore(dir)..budget = 1024;
      final fetcher = CacheFetcher(store, CacheTestRoute(47380, handoff: route), background: downloads)
        ..allowPreload = true;
      final resource = res('next.flac');
      final entry = QueueEntry(item(resource), resource);
      final key = CacheStore.keyFor(resource.uri)!;
      writer.part
        ..owner = WantedTrack.fromItem(key, resource, entry.item).owner
        ..cancelWriter = writer.cancel;
      await store.rememberPartial(key, writer.part);
      downloads.addListener(() {
        if (!downloads.value) fetcher.preload(const []);
      });
      hold = Completer<void>();
      try {
        fetcher.preload([entry]);
        await started.future.timeout(const Duration(seconds: 3));
        await expire();
        expect(downloads.canTransfer, isFalse);
        expect(downloads.value, isTrue);
        hold!.complete();
        await fetcher.pump().timeout(const Duration(seconds: 3));
        expect(calls, ['fetchRange', 'rangeConsumed']);
        expect(downloads.value, isFalse);
        expect(await store.fileOf(store.entry(key)!).readAsBytes(), [1, 2, 3, 4, 5, 6]);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        fetcher.close();
        await fetcher.pump();
      }
    });

    test('a corrupt native suffix fails the final digest', () async {
      writer.part.digest = sha256.convert([1, 2, 3, 4, 5, 6]).toString();
      suffix[2] = 9;
      expect(await writer.write(satellite: (_) => route), isFalse);
      expect(writer.changed, isTrue);
    });

    for (final reason in ['offset', 'tag', 'short', 'transcode', 'resume', 'disabled']) {
      test('keeps the original prefix on $reason', () async {
        if (reason == 'offset') response['content-range'] = 'bytes 2-4/6';
        if (reason == 'tag') response['etag'] = '"other"';
        if (reason == 'short') suffix.removeLast();
        if (reason == 'transcode') response['x-minstrel-transcoded'] = 'aac';
        final cancel = reason == 'resume' || reason == 'disabled';
        if (cancel) hold = Completer<void>();
        final result = downloads.fetchRange(route, writer.part, 3, 6, (_) async => fail('Unexpected adoption'));
        if (cancel) {
          await started.future;
          if (reason == 'resume') {
            downloads.setRoute(paused: false, cellular: false);
          } else {
            downloads.update(enabled: false, hasWork: true);
          }
        }
        expect(await result, isFalse);
        expect(calls, ['fetchRange', if (cancel) 'cancelRange']);
        expect(await writer.file.readAsBytes(), [1, 2, 3]);
        expect(await dir.list().length, 1);
      });
    }
  });

  testWidgets('only opted-in work holds one grant, released on idle or switch off', (tester) async {
    downloads.update(enabled: false, hasWork: true);
    downloads.update(enabled: true, hasWork: false);
    await tester.pump();
    expect(requests, isEmpty);
    expect(downloads.value, isFalse);

    downloads.update(enabled: true, hasWork: true);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(downloads.value, isTrue);
    downloads.resumed();
    downloads.update(enabled: true, hasWork: false);
    await tester.pump(const Duration(milliseconds: 100));
    downloads.update(enabled: true, hasWork: true);
    await tester.pump(const Duration(seconds: 1));
    expect(requests, [true]);
    downloads.update(enabled: true, hasWork: false);
    await tester.pump(const Duration(seconds: 1));
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    downloads.update(enabled: false, hasWork: true);
    await tester.pump();
    expect(requests, [true, false, true, false]);
    expect(changes, requests);
  });

  testWidgets('expiry blocks further tracks until the phone resumes', (tester) async {
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    await expire();
    expect(downloads.value, isFalse);
    downloads.update(enabled: true, hasWork: false);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(requests, [true]);
    downloads.resumed();
    await tester.pump();
    expect(requests, [true, true]);
    expect(changes, [true, false, true]);
  });

  testWidgets('denial or an unavailable channel waits for resume or an explicit toggle', (tester) async {
    respond = (_) async => false;
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    downloads.update(enabled: true, hasWork: false);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(requests, [true]);

    respond = (_) async => throw MissingPluginException();
    downloads.resumed();
    await tester.pump();
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(requests, [true, true]);
    expect(changes, isEmpty);

    respond = null;
    downloads.update(enabled: false, hasWork: true);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(changes, [true]);
  });

  testWidgets('idle during start releases the late grant before starting again', (tester) async {
    final start = Completer<bool>();
    final stop = Completer<bool>();
    respond = (active) => active ? start.future : stop.future;
    downloads.update(enabled: true, hasWork: true);
    downloads.update(enabled: true, hasWork: false);
    await tester.pump();
    expect(requests, [true]);
    start.complete(true);
    await tester.pump();
    expect(changes, isEmpty);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(requests, [true, false]);
    stop.complete(false);
    await tester.pump();
    expect(requests, [true, false, true]);
    expect(changes, [true]);
  });

  testWidgets('expiry wins over a late grant', (tester) async {
    final start = Completer<bool>();
    respond = (_) => start.future;
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    await expire();
    start.complete(true);
    await tester.pump();
    expect(requests, [true]);
    expect(changes, isEmpty);
  });

  testWidgets('resume during a denied start retries once and disposal releases it', (tester) async {
    final start = Completer<bool>();
    respond = (_) => start.future;
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    downloads.resumed();
    respond = null;
    start.complete(false);
    await tester.pump();
    expect(requests, [true, true]);
    expect(downloads.value, isTrue);
    downloads.dispose();
    await tester.pump();
    expect(requests, [true, true, false]);
    expect(changes, [true]);
  });

  testWidgets('disposing during start releases the grant without notifying', (tester) async {
    final start = Completer<bool>();
    respond = (active) => active ? start.future : Future.value(false);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    downloads.dispose();
    start.complete(true);
    await tester.pump();
    expect(requests, [true, false]);
    expect(changes, isEmpty);
  });
}
