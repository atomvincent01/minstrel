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
  late Duration hold;
  late int active;
  late int peak;
  final decoded = find.byWidgetPredicate((w) => w is RawImage && w.image != null);

  setUp(() async {
    hold = Duration.zero;
    active = 0;
    peak = 0;
    requests.clear();
    replies.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.path;
      requests.add(path);
      peak = math.max(peak, ++active);
      try {
        if (hold != Duration.zero) await Future<void>.delayed(hold);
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
        active--;
      }
    });
  });
  tearDown(() => server.close(force: true));

  Uri url(String path) => Uri.http('127.0.0.1:${server.port}', path);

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
    await until(tester, () => requests.length == count && active == 0 && tester.binding.imageCache.pendingImageCount == 0);
    await tester.pump(); // Paint the error and arm any retry before advancing.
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

  testWidgets('visible covers share a four-connection limit and all display on first opening', (tester) async {
    hold = const Duration(milliseconds: 80);
    final paths = List.generate(16, (i) => '/cover-$i');
    final covers = Wrap(children: [for (final path in paths) CoverArt(url(path))]);
    await show(tester, covers);
    await until(tester, () => decoded.evaluate().length == paths.length);
    expect(peak, inInclusiveRange(2, 4));
    expect(requests, unorderedEquals(paths));

    await show(tester, const SizedBox.shrink());
    await show(tester, covers);
    await tester.pump();
    expect(decoded, findsNWidgets(paths.length));
    expect(requests, unorderedEquals(paths));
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
