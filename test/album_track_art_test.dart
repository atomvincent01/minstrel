import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/pages/browse_page.dart';
import 'package:minstrel/playback/audio_handler.dart';
import 'package:minstrel/playback/output.dart';
import 'package:minstrel/widgets/cover_art.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'library_fixtures.dart';

class _Directory extends Fake implements ContentDirectory {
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
          {int start = 0, int count = 200, String filter = '*', String sort = ''}) async =>
      browsePage(objectId == '0' ? root : tracks, start, count);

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
  final player = _Player();
  @override
  final SharedPreferences prefs;

  _Services(this.prefs);
}

void main() {
  testWidgets('opt-in artwork follows each track on a plain server folder with no subfolders', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final services = _Services(await SharedPreferences.getInstance());
    AppServices.instance = services;
    addTearDown(services.player.mediaItem.close);
    addTearDown(services.player.outputListenable.dispose);
    final device = UpnpDevice.parseAll(
        '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
        '<UDN>uuid:server</UDN><friendlyName>Library</friendlyName></device></root>',
        Uri.parse('http://server/description.xml')).single;
    final directory = _Directory();
    final server = MediaServer(device, directory);
    await tester.pumpWidget(MaterialApp(home: BrowsePage(server: server, containerId: '0', title: server.name)));
    await tester.pumpAndSettle();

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

    // The personal build supports identifying a track while editing server playlists.
    expect(services.serverPlaylists.value, isFalse);
    expect(services.trackDetails.value, isFalse);
    await services.trackDetails.setEnabled(true);
    await services.serverPlaylists.setEnabled(true);
    await tester.pumpAndSettle();
    final firstDetails = find.descendant(of: row('First'), matching: find.text('Walter · Album'));
    expect(firstDetails, findsOneWidget);
    expect(artwork('First'), findsOneWidget);
    await services.prefs.reload();
    final restored = _Services(services.prefs);
    addTearDown(restored.player.mediaItem.close);
    addTearDown(restored.player.outputListenable.dispose);
    expect(restored.trackArtwork.value, isTrue);
    expect(restored.trackDetails.value, isTrue);
    expect(restored.serverPlaylists.value, isTrue);
    await services.trackDetails.setEnabled(false);
    await tester.pumpAndSettle();
    expect(firstDetails, findsNothing);
    expect(artwork('First'), findsOneWidget);
    expect(services.serverPlaylists.value, isTrue);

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
