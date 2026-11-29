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

import 'car_library_test.dart' show FakeSource, container, didl, track;

class _Directory extends Fake implements ContentDirectory {
  final tracks = didl([
    track('one', 'First'),
    track('two', 'Second'),
    '<item id="three" parentID="album"><dc:title>Third</dc:title>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
        '<upnp:originalTrackNumber>3</upnp:originalTrackNumber></item>',
    track('film', 'Film', cls: 'object.item.videoItem.movie'),
  ]);
  late final source = FakeSource({
    '0': didl([
      container('album', 'The album'),
      container('playlist', 'The playlist', cls: 'object.container.playlistContainer'),
    ]),
    'album': tracks,
    'playlist': tracks,
  });

  @override
  Future<BrowseResult> browse(String objectId,
          {int start = 0, int count = 200, String filter = '*', String sort = ''}) =>
      source.browse('uuid:server', objectId, start: start, count: count);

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

class _Services extends Fake implements AppServices {
  @override
  final player = _Player();
  @override
  final SharedPreferences prefs;

  _Services(this.prefs);
}

void main() {
  testWidgets('album tracks have their own artwork beside the number and playlists keep their compact rows', (tester) async {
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
    addTearDown(directory.source.changesController.close);
    final server = MediaServer(device, directory);
    await tester.pumpWidget(MaterialApp(home: BrowsePage(server: server, containerId: '0', title: server.name)));
    await tester.pumpAndSettle();

    Finder row(String title) => find.widgetWithText(ItemTile, title);
    Finder artwork(String title) => find.descendant(of: row(title), matching: find.byType(CoverArt));

    await tester.tap(find.text('The album'));
    await tester.pumpAndSettle();
    expect(tester.widget<CoverArt>(artwork('First')).uri, Uri.parse('http://192.168.1.9:9790/art/one.jpg'));
    expect(tester.widget<CoverArt>(artwork('Second')).uri, Uri.parse('http://192.168.1.9:9790/art/two.jpg'));
    expect(tester.widget<CoverArt>(artwork('Third')).uri, isNull);
    expect(tester.getSize(artwork('Third')), const Size.square(32));
    expect(tester.getRect(artwork('Third')).right, lessThanOrEqualTo(tester.getRect(find.text('3')).left));
    expect(tester.getRect(find.text('3')).right, lessThanOrEqualTo(tester.getRect(find.text('Third')).left));
    expect(artwork('Film'), findsNothing);
    final albumRowHeight = tester.getSize(row('Third')).height;

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('The playlist'));
    await tester.pumpAndSettle();
    expect(find.byType(ItemTile), findsNWidgets(4));
    expect(find.descendant(of: find.byType(ItemTile), matching: find.byType(CoverArt)), findsNothing);
    expect(find.text('3'), findsOneWidget);
    expect(tester.getSize(row('Third')).height, albumRowHeight);
  });
}
