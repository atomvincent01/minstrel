import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/flac_description.dart';
import 'package:minstrel/widgets/track_info.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'http_binding.dart';

List<int> _flac(List<String> fields, {int picture = 0}) {
  List<int> little(int n) => (ByteData(4)..setUint32(0, n, Endian.little)).buffer.asUint8List();
  final comments = [...little(0), ...little(fields.length)];
  for (final field in fields) {
    final bytes = utf8.encode(field);
    comments.addAll([...little(bytes.length), ...bytes]);
  }
  List<int> block(int type, List<int> bytes) =>
      [type, bytes.length >> 16, (bytes.length >> 8) & 255, bytes.length & 255, ...bytes];
  return [
    ...ascii.encode('fLaC'),
    ...block(0, List.filled(34, 0)),
    if (picture > 0) ...block(6, List.filled(picture, 0)),
    ...block(0x84, comments),
  ];
}

void main() {
  HttpBinding();
  late HttpServer server;
  late Uri uri;
  late List<int> file;
  final starts = <int>[];
  final long = List.generate(30, (i) => '$i. Grüße – 東京').join('\n');

  setUp(() async {
    starts.clear();
    file = _flac(['description=$long']);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    uri = Uri.http('127.0.0.1:${server.port}', '/mix.flac');
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      final parts = range.substring('bytes='.length).split('-').map(int.parse).toList();
      final start = parts.first;
      starts.add(start);
      final end = parts.last.clamp(0, file.length - 1);
      final response = request.response;
      if (request.uri.query == 'ignored') {
        response.statusCode = HttpStatus.ok;
      } else if (start > end) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      } else {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${file.length}');
        response.add(file.sublist(start, end + 1));
      }
      await response.close();
    });
    addTearDown(() => server.close(force: true));
  });

  test('skips large artwork and reads the complete UTF-8 comment block', () async {
    final large = List.filled(12, long).join('\n');
    file = _flac(['COMMENT=short', 'Description=$large', 'DESCRIPTION=More'], picture: 300000);
    expect(await flacDescription(uri), '$large\n\nMore');
    expect(starts, [0, 300046, 300050]);
  });

  test('comment fallback, missing tags, invalid lengths and ignored ranges', () async {
    file = _flac(['COMMENT=$long']);
    expect(await flacDescription(uri), long);
    expect(await flacDescription(uri.replace(query: 'ignored')), isNull);
    file = _flac(['TITLE=No description']);
    expect(await flacDescription(uri), isNull);
    file = _flac(['DESCRIPTION=$long'])..removeLast();
    expect(await flacDescription(uri), isNull);
    file = _flac(['DESCRIPTION=$long'])..setRange(54, 58, [255, 255, 255, 255]);
    expect(await flacDescription(uri), isNull);
  });

  Future<void> openInfo(WidgetTester tester, Uri url) async {
    final item = parseDidlLite('<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/">'
        '<item id="1" parentID="0"><dc:title>Mix</dc:title><dc:description>Short...</dc:description>'
        '<res protocolInfo="http-get:*:audio/flac:*">$url</res></item></DIDL-Lite>').single as DidlItem;
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    showTrackInfo(tester.element(find.byType(Scaffold)), item);
    await tester.pumpAndSettle();
    expect(find.byType(SelectableText), findsNothing);
    await tester.tap(find.text('Description'));
    await tester.pumpAndSettle();
    // A preview can be visible before the real socket has finished.
    final lookup = tester.widget<FutureBuilder<String?>>(find.byType(FutureBuilder<String?>)).future!;
    var done = false;
    lookup.then((_) => done = true);
    final timer = Stopwatch()..start();
    while (!done && timer.elapsed < const Duration(seconds: 5)) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(done, isTrue);
    // The lookup can finish after the last pump. Rebuild with its result.
    await tester.pump();
    expect(starts, [0]);
  }

  testWidgets('Track info expands beyond the server preview and keeps one request', (tester) async {
    await openInfo(tester, uri);
    expect(find.text(long), findsOneWidget);
    expect(find.text('Short...'), findsNothing);
    await tester.tap(find.text('Description'));
    await tester.pumpAndSettle();
    expect(find.text(long), findsNothing);
    expect(starts, [0]);
  });

  testWidgets('keeps the UPnP description if ranges are unavailable', (tester) async {
    await openInfo(tester, uri.replace(query: 'ignored'));
    expect(find.text('Short...'), findsOneWidget);
  });
}
