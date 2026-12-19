// Naming a file the save sheet will offer, and picking which copy to fetch.
// The name comes from the server, so it is also where a hostile one would
// try to get out of the directory it is written to.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/download/save_copy.dart';
import 'package:minstrel/homes.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'http_binding.dart';

class _Homes extends Fake implements Homes {
  @override
  final proxy = HomeProxy();
}

class _Services extends Fake implements AppServices {
  @override
  final homes = _Homes();
}

DidlItem video(String title, List<DidlResource> resources) => parseDidlLite(
      '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
      '<item id="1" parentID="0" restricted="1"><dc:title>$title</dc:title>'
      '<upnp:class>object.item.videoItem</upnp:class>'
      '${resources.map((r) => '<res protocolInfo="http-get:*:${r.mimeType}:*"'
          '${r.size == null ? '' : ' size="${r.size}"'}>${r.uri}</res>').join()}'
      '</item></DIDL-Lite>',
    ).whereType<DidlItem>().single;

DidlResource res(String uri, {String mime = 'video/mp4', int? size}) => DidlResource(
      uri: Uri.parse(uri),
      protocolInfo: ProtocolInfo.parse('http-get:*:$mime:*'),
      size: size,
    );

void main() {
  HttpBinding();

  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const storage = MethodChannel('org.minstrelplayer/storage');

  test('only direct LAN addresses without private parameters may leave the app', () async {
    expect(await canStreamExternally(Uri.parse('http://192.168.1.3:49152/movie.mp4')), isTrue);
    for (final url in [
      'http://127.0.0.1:8080/h/id/u/server:80/movie.mp4',
      'http://192.168.1.3:8080/r/secret/h/id/movie.mp4',
      'https://user:password@192.168.1.3/video',
      'https://10.1.1.1/video?token=secret',
      'https://10.1.1.1/video#secret',
      'https://example.org/video.mp4',
      'file:///video.mp4',
    ]) {
      expect(await canStreamExternally(Uri.parse(url)), isFalse, reason: url);
    }
  });

  setUpAll(() {
    final services = _Services();
    AppServices.instance = services;
    addTearDown(services.homes.proxy.close);
  });

  Future<void> prepare(WidgetTester tester) =>
      tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('Video'))));

  testWidgets('Android hands a LAN stream straight to an external player', (tester) async {
    await prepare(tester);
    const url = 'http://192.168.1.3:49152/movie.mp4';
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(storage, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(storage, null));
    await saveACopy(tester.element(find.text('Video')), video('Movie', [res(url)]), openVideo: true);
    expect(calls.single.method, 'openVideo');
    expect(calls.single.arguments, {'url': url, 'mimeType': 'video/mp4'});
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets('an unavailable player offers a download before fetching', (tester) async {
    await prepare(tester);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(storage, (call) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(storage, null));
    final done = saveACopy(tester.element(find.text('Video')),
        video('Movie', [res('http://10.0.0.1/movie.mp4')]), openVideo: true);
    await tester.pumpAndSettle();
    expect(find.text('Download a copy instead?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await done;
    expect(find.text('Fetching'), findsNothing);
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets('video downloads and file handoffs use the film bytes and title', (tester) async {
    await prepare(tester);
    final messenger = tester.binding.defaultBinaryMessenger;
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('minstrel-video-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      const bytes = [1, 2, 3, 4, 5];
      final requests = <String>[];
      server.listen((request) async {
        requests.add(request.uri.path);
        request.response.add(bytes);
        await request.response.close();
      });
      final origin = 'http://127.0.0.1:${server.port}';
      final item = video('Interview', [
        res('$origin/poster.jpg', mime: 'image/jpeg', size: 4000),
        res('$origin/file.mp4'),
      ]);
      messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
      MethodCall? saved;
      messenger.setMockMethodCallHandler(storage, (call) async {
        saved = call;
        if (call.method == 'openVideo') return true;
        return {'status': 'saved'};
      });
      try {
        await saveACopy(tester.element(find.text('Video')), item);
        expect(requests, ['/file.mp4']);
        expect(saved?.method, 'saveCopy');
        final args = saved!.arguments as Map;
        expect(args['name'], 'Interview.mp4');
        expect(args['mimeType'], 'video/mp4');
        expect(await File(args['path'] as String).readAsBytes(), bytes);
        final handed = <String>{};
        for (var i = 0; i < 2; i++) {
          await saveACopy(tester.element(find.text('Video')), item, openVideo: true);
          expect(saved?.method, 'openVideo');
          final args = saved!.arguments as Map;
          expect(args.keys, unorderedEquals(['path', 'mimeType']));
          expect(args['mimeType'], 'video/mp4');
          handed.add(args['path'] as String);
        }
        expect(handed, hasLength(2));
        for (final path in handed) {
          expect(await File(path).readAsBytes(), bytes);
        }
        expect(requests, List.filled(3, '/file.mp4'));
      } finally {
        messenger.setMockMethodCallHandler(paths, null);
        messenger.setMockMethodCallHandler(storage, null);
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('Saved Interview.mp4'), findsOneWidget);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  group('what to fetch', () {
    test('the largest copy: a thumbnail is not what "save" means', () {
      final item = video('Film', [
        res('http://s/thumb.jpg', mime: 'image/jpeg', size: 40000),
        res('http://s/film.mp4', size: 900000000),
      ]);
      expect(biggestResource(item)!.uri.path, '/film.mp4');
    });

    test('a film without a size wins over artwork, sidecars and generic files', () {
      final poster = res('http://s/cover.jpg', mime: 'image/jpeg', size: 40000);
      final subtitles = res('http://s/movie.srt', mime: 'text/plain', size: 1000);
      final generic = res('http://s/content/2', mime: 'application/octet-stream', size: 800000);
      final film = res('https://s/film.mp4');
      expect(biggestResource(video('Film', [poster, subtitles, generic, film]))?.uri, film.uri);
      expect(biggestResource(video('Film', [poster, generic]))?.uri, generic.uri);
      expect(biggestResource(video('Film', [poster, subtitles])), isNull);
    });

    test('nothing fetchable over http is nothing to save', () {
      final item = video('Film', [res('rtsp://s/live')]);
      expect(biggestResource(item), isNull);
    });
  });

  group('what to call it', () {
    test('playlist export keeps the container title and the source playlist extension', () {
      for (final title in ['Hörprobe. Live', 'Hörprobe. Live.m3u8']) {
        final playlist = parseDidlLite(wrapDidlLite(
            '<container id="109"><dc:title>$title</dc:title><upnp:class>${DidlContainer.playlistClass}</upnp:class>'
            '<res protocolInfo="http-get:*:image/jpeg:*">http://s/cover.jpg</res>'
            '<res protocolInfo="http-get:*:audio/x-mpegurl:*">http://s/media/object_id/109/res_id/0/group/default</res>'
            '<res protocolInfo="http-get:*:audio/x-mpegurl:*">http://s/media/object_id/108/res_id/0/group/default/ext/file.m3u8</res>'
            '</container>')).single;
        final source = playlist.playlistResource!;
        expect(source.uri.path, contains('/108/'));
        expect(saveFileName(playlist, source), 'Hörprobe. Live.m3u8');
      }
    });

    test("the server's own file name, which is what it is called at home", () {
      final r = res('http://s/movies/The%20Film%20(1954).mkv', mime: 'video/x-matroska');
      expect(saveFileName(video('The Film', [r]), r), 'The Film (1954).mkv');
    });

    test('generic media URLs save with the title and the video format', () {
      final mkv = res('http://s/media/ext/file.eng.mkv', mime: 'video/x-matroska');
      final webm = res('http://s/media/ext/file.mkv', mime: 'video/webm');
      final mp4 = res('http://s/media/ext/file.und.mp4');
      expect(saveFileName(video('Interview', [mkv]), mkv), 'Interview.mkv');
      expect(saveFileName(video('A/B', [webm]), webm), 'A_B.webm');
      expect(saveFileName(video('Film.MP4', [mp4]), mp4), 'Film.MP4');
    });

    test('the title plus an extension, when the URL has no name', () {
      final r = res('http://s/content/media/id/4821');
      expect(saveFileName(video('Holiday', [r]), r), 'Holiday.mp4');
    });

    test('an unknown format leaves the extension off rather than guessing', () {
      final r = res('http://s/get?id=9', mime: 'application/x-weird');
      expect(saveFileName(video('Thing', [r]), r), 'Thing');
    });

    test('a name cannot climb out of the directory it is written to', () {
      final r = res('http://s/%2e%2e%2f%2e%2e%2fetc%2fpasswd');
      final name = saveFileName(video('x', [r]), r);
      expect(name, isNot(contains('/')));
      expect(name, isNot(contains(r'\')));
    });

    test('a title with separators in it is made safe too', () {
      final r = res('http://s/content/4821');
      expect(saveFileName(video('AC/DC: Live', [r]), r), 'AC_DC_ Live.mp4');
    });

    test('a title that is nothing usable still gives a file name', () {
      final r = res('http://s/content/4821', mime: 'application/x-weird');
      expect(saveFileName(video('..', [r]), r), 'download');
    });
  });
}
