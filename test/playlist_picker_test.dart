import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/widgets/playlist_picker.dart';
import 'package:minstrel_core/minstrel_core.dart';

class _Directory extends Fake implements ContentDirectory {
  final writes = <(String, String, String)>[];
  bool refuseAppend = false;

  @override
  Future<Set<String>> playlistActions() async => {'CreateObject', 'CreateReference'};

  @override
  Future<DidlObject?> metadata(String id) async => null;

  @override
  Stream<List<DidlObject>> browseAll(String id, {int pageSize = 200}) async* {
    yield parseDidlLite(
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

void main() {
  late _Directory directory;
  setUp(() => directory = _Directory());

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  Future<void> open(WidgetTester tester, String folder) async {
    final server = MediaServer(
      UpnpDevice.parseAll(
        '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
        '<UDN>uuid:test</UDN><friendlyName>Server</friendlyName></device></root>',
        Uri.parse('http://server/'),
      ).single,
      directory,
    );
    final track =
        parseDidlLite(wrapDidlLite('<item id="42"><dc:title>Track</dc:title></item>')).single as DidlItem;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showPlaylistPicker(context, server, track),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tap(tester, 'Open');
    expect(find.text('New playlist here'), findsNothing);
    await tap(tester, folder);
  }

  testWidgets('adds to the copy of Mix in the selected folder', (tester) async {
    await open(tester, 'Private');
    await tap(tester, 'Mix');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
    expect(find.text('Added “Track” to “Mix”'), findsOneWidget);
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
