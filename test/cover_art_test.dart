import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/widgets/cover_art.dart';

// A 50-pixel blue square. Rendering a frame exercises the real image decoder.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAADIAAAAyCAYAAAAeP4ixAAAASElEQVR42u3PMQ0AMAgA'
  'sGFjL/4tYQU08JLWQSN/9TsgRERERERERERERERERERERERERERERERERERERERERERERE'
  'REREQ2BgNuaUcSjuqqAAAAAElFTkSuQmCC',
);

class _HttpBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

void main() {
  _HttpBinding();
  late HttpServer server;
  final requests = <String>[];
  // A null response simulates a socket closing before the HTTP status arrives.
  final replies = <String, List<int?>>{};
  final active = <int, int>{};
  final peak = <int, int>{};
  Completer<void>? release;
  final decoded = find.byWidgetPredicate((w) => w is RawImage && w.image != null);

  Future<HttpServer> startServer() async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final port = origin.port;
    active[port] = 0;
    peak[port] = 0;
    origin.listen((request) async {
      final path = request.uri.path;
      requests.add(path);
      active[port] = active[port]! + 1;
      peak[port] = math.max(peak[port]!, active[port]!);
      try {
        await release?.future;
        final statuses = replies[path] ?? const [200];
        final status = statuses.length > 1 ? statuses.removeAt(0) : statuses.single;
        final response = request.response;
        response.persistentConnection = false;
        if (status == null) {
          (await response.detachSocket(writeHeaders: false)).destroy();
          return;
        }
        response.statusCode = status;
        if (status == 200) {
          response.headers.contentType = ContentType('image', 'png');
          response.add(_png);
        }
        await response.close();
      } finally {
        active[port] = active[port]! - 1;
      }
    });
    addTearDown(() => origin.close(force: true));
    return origin;
  }

  setUp(() async {
    requests.clear();
    replies.clear();
    active.clear();
    peak.clear();
    server = await startServer();
  });

  Uri url(String path, [HttpServer? origin]) => Uri.http('127.0.0.1:${(origin ?? server).port}', path);

  Future<void> show(WidgetTester tester, Widget content) =>
      tester.pumpWidget(MaterialApp(home: Center(child: content)));

  // Socket I/O and PNG decoding use real time; widget retry timers use pump.
  Future<void> until(WidgetTester tester, bool Function() ready, {Duration step = Duration.zero}) async {
    final elapsed = Stopwatch()..start();
    do {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(step);
      if (ready()) return;
    } while (elapsed.elapsed < const Duration(seconds: 8));
    fail('Timed out waiting for artwork; requests: $requests, active: $active, decoded: ${decoded.evaluate().length}');
  }

  Future<void> waitForResponse(WidgetTester tester, int count) async {
    await until(tester, () => requests.length == count &&
        active.values.every((n) => n == 0) && tester.binding.imageCache.pendingImageCount == 0);
    await tester.pump(); // Paint the error and arm any retry before advancing.
  }

  Widget covers(Iterable<Uri> urls) => Wrap(children: [for (final uri in urls) CoverArt(uri)]);

  Future<void> displayBurst(WidgetTester tester, List<Uri> urls, bool Function() admitted) async {
    release = Completer<void>();
    try {
      await show(tester, covers(urls));
      await until(tester, admitted);
    } finally {
      release!.complete();
      release = null;
    }
    await until(tester, () => decoded.evaluate().length == urls.length);
  }

  for (final status in <int?>[503, null]) {
    testWidgets('a stationary cover recovers after ${status ?? "a dropped connection"}', (tester) async {
      replies['/art'] = [status, 200];
      await show(tester, CoverArt(url('/art')));
      await waitForResponse(tester, 1);
      expect(find.byIcon(Icons.music_note), findsOneWidget);
      await until(tester, () => decoded.evaluate().isNotEmpty, step: const Duration(milliseconds: 100));
      expect(decoded, findsOneWidget);
      expect(find.byIcon(Icons.music_note), findsNothing);
      expect(requests, ['/art', '/art']);
    });
  }

  testWidgets('a healthy origin loads all covers concurrently and reuses their decoded frames', (tester) async {
    final paths = List.generate(16, (i) => '/cover-$i');
    final urls = paths.map((path) => url(path)).toList();
    await displayBurst(tester, urls, () => active[server.port] == urls.length);
    expect(requests, unorderedEquals(paths));

    await show(tester, const SizedBox.shrink());
    await show(tester, covers(urls));
    await tester.pump();
    expect(decoded, findsNWidgets(paths.length));
    expect(requests, unorderedEquals(paths));
  });

  testWidgets('a dropped connection limits only its origin; 404 and 503 leave another port unrestricted', (tester) async {
    final other = (await tester.runAsync(startServer))!;
    replies['/drop'] = [null];
    replies['/missing'] = [404];
    replies['/busy'] = [503];
    await show(tester, covers([url('/drop'), url('/missing', other), url('/busy', other)]));
    await waitForResponse(tester, 3);

    final limited = List.generate(12, (i) => url('/limited-$i'));
    final normal = List.generate(12, (i) => url('/normal-$i', other));
    await displayBurst(tester, [...limited, ...normal],
        () => active[server.port]! >= 4 && active[other.port] == normal.length);
    expect(peak[server.port], 4);
    expect(requests, unorderedEquals([
      '/drop', '/missing', '/busy', ...limited.map((u) => u.path), ...normal.map((u) => u.path),
    ]));
  });

  testWidgets('404 stays a placeholder and a permanently busy server is retried only twice', (tester) async {
    replies['/missing'] = [404];
    replies['/busy'] = [503];
    await show(tester, Row(children: [CoverArt(url('/missing')), CoverArt(url('/busy'))]));
    await waitForResponse(tester, 2);
    for (final count in [3, 4]) {
      await tester.pump(const Duration(seconds: 5));
      await waitForResponse(tester, count);
    }
    await tester.pump(const Duration(minutes: 1));
    expect(tester.binding.imageCache.pendingImageCount, 0);
    expect(find.byIcon(Icons.music_note), findsNWidgets(2));
    expect(requests, unorderedEquals(['/missing', '/busy', '/busy', '/busy']));
  });

  testWidgets('changing the URI and disposing the tile cancel obsolete retries', (tester) async {
    replies['/old'] = [503];
    replies['/new'] = [503];
    await show(tester, CoverArt(url('/old')));
    await waitForResponse(tester, 1);
    await tester.pump(const Duration(milliseconds: 300));
    await show(tester, CoverArt(url('/new')));
    await waitForResponse(tester, 2);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.binding.imageCache.pendingImageCount, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(minutes: 1));
    expect(requests, ['/old', '/new']);
    expect(tester.takeException(), isNull);
  });
}
