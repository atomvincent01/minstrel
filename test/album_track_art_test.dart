import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/cache/cache_store.dart';
import 'package:minstrel/pages/browse_page.dart';
import 'package:minstrel/playback/audio_handler.dart';
import 'package:minstrel/playback/output.dart';
import 'package:minstrel/widgets/cover_art.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'library_fixtures.dart';

class _Directory extends Fake implements ContentDirectory {
  int? pageSize;
  final starts = <int>[];
  final tracks = didl([
    track('one', 'First'),
    track('two', 'Second'),
    '<item id="three" parentID="album"><dc:title>Third</dc:title>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
        '<upnp:originalTrackNumber>3</upnp:originalTrackNumber></item>',
    track('film', 'Film', cls: 'object.item.videoItem.movie'),
  ]);
  final root = didl([
    container('album', 'The album', cls: 'object.container'),
    track('loose', 'Loose track'),
  ]);

  @override
  Future<BrowseResult> browse(String objectId,
          {int start = 0, int count = 200, String filter = '*', String sort = ''}) async {
    starts.add(start);
    return browsePage(objectId == '0' ? root : tracks, start, pageSize ?? count);
  }

  @override
  Future<String> searchCapabilities() async => '';
}

class _Output extends Fake implements Output {
  @override
  String get name => 'This device';
  @override
  bool get isLocal => true;
}

class _Player extends Fake implements MinstrelAudioHandler {
  @override
  final mediaItem = BehaviorSubject<MediaItem?>.seeded(null);
  @override
  final outputListenable = ValueNotifier<Output>(_Output());
  @override
  Output get output => outputListenable.value;
}

class _Services extends Fake with AppPreferences implements AppServices {
  @override
  final cache = CacheStore(Directory.systemTemp)..enabled = false;
  @override
  final player = _Player();
  @override
  final SharedPreferences prefs;

  _Services(this.prefs);
}

void main() {
  late _Services services;
  late _Directory directory;
  late MediaServer server;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    services = _Services(await SharedPreferences.getInstance());
    AppServices.instance = services;
    addTearDown(services.player.mediaItem.close);
    addTearDown(services.player.outputListenable.dispose);
  });
  setUp(() {
    final device = UpnpDevice.parseAll(
        '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
        '<UDN>uuid:server</UDN><friendlyName>Library</friendlyName></device></root>',
        Uri.parse('http://server/description.xml')).single;
    directory = _Directory();
    server = MediaServer(device, directory);
  });

  Future<void> browse(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: BrowsePage(server: server, containerId: '0', title: server.name)));
    await tester.pumpAndSettle();
  }

  testWidgets('an open folder refreshes after a playlist write on the same server', (tester) async {
    await browse(tester);
    directory.root.addAll(didl([container('mix', 'New mix', cls: DidlContainer.playlistClass)]));
    MediaServer(server.device, directory, homeId: 'other-home').playlistChanged('0', 'mix');
    server.playlistChanged('unrelated-folder', 'mix');
    await tester.pumpAndSettle();
    expect(find.text('New mix'), findsNothing);
    MediaServer(server.device, directory).playlistChanged('0', 'mix');
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('New mix'), findsOneWidget);
  });

  testWidgets('playlist rows match a unique sibling URL across short pages', (tester) async {
    String entry(String id, String title, String source, {bool folder = false, String parent = '0'}) {
      final tag = folder ? 'container' : 'item';
      final type = folder ? DidlContainer.playlistClass : 'object.item.playlistItem';
      return '<$tag id="$id" parentID="$parent"><dc:title>$title</dc:title><upnp:class>$type</upnp:class>'
          '<res protocolInfo="http-get:*:audio/x-mpegurl:*" size="53">http://music/$source/file.m3u8</res></$tag>';
    }
    directory.pageSize = 2;
    directory.root
      ..clear()
      ..addAll(didl([
        entry('1', 'Kür…', 'a'),
        entry('2', 'Other parent', 'a', parent: '9'),
        entry('3', 'Kürzlich. gehört', 'a', folder: true),
        entry('4', 'Separate file', 'b'),
        entry('5', 'Two sources', 'c', folder: true),
        entry('6', 'Copy 1', 'c'),
        entry('7', 'Copy 2', 'c'),
      ]));
    await browse(tester);
    expect(directory.starts, [0, 2, 4, 6]);
    expect(find.text('Kür…'), findsNothing);
    for (final title in ['Kürzlich. gehört', 'Other parent', 'Separate file', 'Two sources', 'Copy 1', 'Copy 2']) {
      expect(find.text(title), findsOneWidget);
    }
    await tester.longPress(find.text('Kürzlich. gehört'));
    await tester.pumpAndSettle();
    expect(find.text('Save a copy…'), findsOneWidget);
    expect(find.text('Play now'), findsOneWidget);
    expect(find.text('Edit playlist'), findsNothing);
    expect(find.text('Delete playlist'), findsNothing);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.widgetWithText(ItemTile, 'Separate file'), matching: find.byTooltip('More')));
    await tester.pumpAndSettle();
    expect(find.text('Save a copy…'), findsOneWidget);
    expect(find.text('Play now'), findsNothing);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Kürzlich. gehört'));
    await tester.pumpAndSettle();
    expect(find.text('First'), findsOneWidget);
  });

  testWidgets('opt-in artwork follows each track on a plain server folder with no subfolders', (tester) async {
    await browse(tester);
    Finder row(String title) => find.widgetWithText(ItemTile, title);
    Finder artwork(String title) => find.descendant(of: row(title), matching: find.byType(CoverArt));

    await tester.tap(find.text('The album'));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byType(ItemTile), matching: find.byType(CoverArt)), findsNothing);
    final compactHeight = tester.getSize(row('Third')).height;
    await services.trackArtwork.setEnabled(true);
    await tester.pumpAndSettle();
    expect(tester.widget<CoverArt>(artwork('First')).uri, Uri.parse('http://192.168.1.9:9790/art/one.jpg'));
    expect(tester.widget<CoverArt>(artwork('Second')).uri, Uri.parse('http://192.168.1.9:9790/art/two.jpg'));
    expect(tester.widget<CoverArt>(artwork('Third')).uri, isNull);
    expect(tester.getSize(artwork('Third')), const Size.square(32));
    expect(tester.getRect(artwork('Third')).right, lessThanOrEqualTo(tester.getRect(find.text('3')).left));
    expect(tester.getRect(find.text('3')).right, lessThanOrEqualTo(tester.getRect(find.text('Third')).left));
    expect(artwork('Film'), findsNothing);
    expect(tester.getSize(row('Third')).height, compactHeight);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(row('Loose track'), findsOneWidget);
    expect(artwork('Loose track'), findsNothing);
    await tester.tap(find.text('The album'));
    await tester.pumpAndSettle();
    expect(artwork('First'), findsOneWidget);
    await services.trackArtwork.setEnabled(false);
    await tester.pumpAndSettle();
    expect(find.byType(ItemTile), findsNWidgets(4));
    expect(find.descendant(of: find.byType(ItemTile), matching: find.byType(CoverArt)), findsNothing);
    expect(find.text('3'), findsOneWidget);
    expect(tester.getSize(row('Third')).height, compactHeight);
  });
}
