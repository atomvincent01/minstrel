import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/widgets/playlist_picker.dart';
import 'package:minstrel/widgets/track_info.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Directory extends Fake implements ContentDirectory {
  final writes = <(String, String, String)>[];
  final browseRequests = <(String, int)>[];
  final actions = {'CreateObject', 'CreateReference'};
  int probes = 0;
  bool refuseAppend = false;
  bool shortPages = false;

  @override
  Future<Set<String>> playlistActions() async {
    probes++;
    return actions;
  }

  @override
  Future<DidlObject?> metadata(String id) async => null;

  @override
  Future<BrowseResult> browse(String id, {int start = 0, int count = 200, String filter = '*', String sort = ''}) async {
    browseRequests.add((id, start));
    final children = parseDidlLite(
      wrapDidlLite(
        id == '0'
            ? ['Party', 'Private']
                  .map(
                    (name) =>
                        '<container id="$name" restricted="0"><dc:title>$name</dc:title>'
                        '<upnp:createClass>${DidlContainer.playlistClass}</upnp:createClass></container>',
                  )
                  .join()
            : '<container id="$id/mix" restricted="0"><dc:title>Mix</dc:title>'
                  '<upnp:class>${DidlContainer.playlistClass}</upnp:class></container>',
      ),
    );
    return BrowseResult(children.skip(start).take(shortPages ? 1 : count).toList(), children.length, 1);
  }

  @override
  Future<String> createPlaylist(String folderId, String title) async {
    writes.add(('create', folderId, title));
    return '$folderId/new';
  }

  @override
  Future<String> addToPlaylist(String playlistId, String trackId) async {
    writes.add(('append', playlistId, trackId));
    if (refuseAppend) throw UpnpActionException('CreateReference', code: 713);
    return 'reference';
  }
}

class _Registry extends Fake implements DeviceRegistry {
  final MediaServer source;
  _Registry(this.source);

  @override
  MediaServer? server(String udn) => udn == source.udn ? source : null;
}

class _Services extends Fake with AppPreferences implements AppServices {
  @override
  final SharedPreferences prefs;
  @override
  final DeviceRegistry registry;

  _Services(this.prefs, this.registry);
}

void main() {
  late _Directory directory;
  late MediaServer server;
  late DidlItem track;
  setUp(() {
    directory = _Directory();
    server = MediaServer(
      UpnpDevice.parseAll(
        '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
        '<UDN>uuid:test</UDN><friendlyName>Server</friendlyName></device></root>',
        Uri.parse('http://server/'),
      ).single,
      directory,
    );
    track = parseDidlLite(wrapDidlLite('<item id="42"><dc:title>Track</dc:title>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class></item>'), serverUdn: server.udn).single as DidlItem;
  });

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  Future<void> launch(WidgetTester tester, void Function(BuildContext) open) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => open(context),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tap(tester, 'Open');
  }

  Future<void> open(WidgetTester tester, String folder) async {
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('New playlist here'), findsNothing);
    await tap(tester, folder);
  }

  testWidgets('track info offers server playlists only after opt-in and advertised support', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final app = _Services(await SharedPreferences.getInstance(), _Registry(server));
    AppServices.instance = app;
    await launch(tester, (context) => showTrackInfo(context, track));
    expect(find.text('Add to server playlist'), findsNothing);
    expect(directory.probes, 0);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();

    await app.serverPlaylists.setEnabled(true);
    directory.actions.remove('CreateReference');
    await tap(tester, 'Open');
    expect(find.text('Add to server playlist'), findsNothing);
    expect(directory.probes, isPositive);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();

    directory.actions.add('CreateReference');
    await tap(tester, 'Open');
    await tap(tester, 'Add to server playlist');
    await tap(tester, 'Party');
    await tap(tester, 'Mix');
    expect(directory.writes, [('append', 'Party/mix', '42')]);
  });

  testWidgets('adds to the copy of Mix in the selected folder', (tester) async {
    await open(tester, 'Private');
    await tap(tester, 'Mix');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
    expect(find.text('Added “Track” to “Mix”'), findsOneWidget);
  });

  testWidgets('browses nested destinations one page at a time on demand', (tester) async {
    directory.shortPages = true;
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(directory.browseRequests, [('0', 0)]);
    expect(find.text('Private'), findsNothing);
    await tap(tester, 'Load more');
    expect(directory.browseRequests, [('0', 0), ('0', 1)]);
    expect(find.text('Load more'), findsNothing);
    await tap(tester, 'Private');
    await tap(tester, 'Mix');
    expect(directory.browseRequests.last, ('Private', 0));
    expect(directory.writes, [('append', 'Private/mix', '42')]);
  });

  testWidgets('cancelling the name dialog leaves the server untouched', (tester) async {
    await open(tester, 'Party');
    await tap(tester, 'New playlist here');
    await tap(tester, 'Cancel');
    expect(directory.writes, isEmpty);
    expect(find.text('New playlist here'), findsOneWidget);
  });

  for (final refuseAppend in [false, true]) {
    testWidgets('creates in the chosen folder then reports append ${refuseAppend ? 'failure' : 'success'}', (
      tester,
    ) async {
      directory.refuseAppend = refuseAppend;
      await open(tester, 'Party');
      await tap(tester, 'New playlist here');
      await tester.enterText(find.byType(TextField), 'Late Night');
      await tap(tester, 'Create and add');
      expect(directory.writes, [('create', 'Party', 'Late Night'), ('append', 'Party/new', '42')]);
      if (refuseAppend) {
        expect(find.textContaining('Created “Late Night”'), findsOneWidget);
        expect(find.text('New playlist here'), findsOneWidget);
      } else {
        expect(find.text('Added “Track” to “Late Night”'), findsOneWidget);
      }
    });
  }
}
