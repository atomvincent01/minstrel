import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/pages/browse_page.dart';
import 'package:minstrel/pages/search_page.dart';
import 'package:minstrel/widgets/playlist_picker.dart';
import 'package:minstrel/widgets/track_info.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'library_fixtures.dart' as fixtures;

String _playlistXml(String id, {bool restricted = false, String title = 'Mix', String? parent}) =>
    '<container id="$id" parentID="${parent ?? id.split("/").first}" restricted="${restricted ? 1 : 0}"><dc:title>$title</dc:title>'
    '<upnp:class>${DidlContainer.playlistClass}</upnp:class></container>';

class _Directory extends ContentDirectory {
  final writes = <(String, String, String)>[];
  final browseRequests = <(String, int)>[];
  final folderContents = <String, String>{};
  final folderCreation = <String>{};
  final actions = {'CreateObject', 'CreateReference'};
  int probes = 0;
  bool refuseAppend = false;
  String? lostAppendReply;
  bool prependReferences = false;
  bool shortPages = false;
  bool wholeTreeWritable = false;
  String? emptyFolder;
  String? browseFailure;
  final entries = ['101', '102', '103', '104'];
  final sources = {'101': '42', '102': '17', '103': '42', '104': '29'};
  String? restrictedEntry;
  void Function()? afterRemoval;
  Object? writeError;
  Completer<void>? reading;
  String? readingFolder;
  Completer<void>? appending;

  _Directory({String host = '192.168.1.42'})
      : super(
          SoapClient(MockClient((req) async => throw StateError('Unexpected HTTP request: ${req.url}'))),
          UpnpService(serviceType: 'ContentDirectory', serviceId: 'cd',
              controlUrl: Uri.http(host, '/control'), eventSubUrl: Uri.http(host, '/events'),
              scpdUrl: Uri.http(host, '/scpd')),
        );

  @override
  Future<Set<String>> playlistActions() async {
    probes++;
    return actions;
  }

  String _folderXml(String id, String parent, String title, {bool? writable}) {
    writable ??= wholeTreeWritable || ['Party', 'Private', 'Empty'].contains(id);
    return '<container id="$id" parentID="$parent" restricted="${writable ? 0 : 1}"><dc:title>$title</dc:title>'
        '<upnp:class>object.container.storageFolder</upnp:class>'
        '${writable ? "<upnp:createClass>${DidlContainer.playlistClass}</upnp:createClass>" : ""}'
        '${folderCreation.contains(id) ? "<upnp:createClass>object.container.storageFolder</upnp:createClass>" : ""}</container>';
  }

  @override
  Future<DidlObject?> metadata(String id) async {
    if (id == '0') return parseDidlLite(wrapDidlLite(_folderXml('0', '-1', 'Server'))).single;
    final playlist = id.endsWith('/mix');
    if (!playlist && !entries.contains(id)) {
      return folderContents.values.expand((xml) => parseDidlLite(wrapDidlLite(xml)))
          .where((entry) => entry.id == id).firstOrNull;
    }
    final xml = playlist ? _playlistXml(id) : _entryXml('Private/mix', id);
    return parseDidlLite(wrapDidlLite(xml)).single;
  }

  String _entryXml(String playlistId, String entry) {
    final source = sources[entry];
    final title = source == '42' ? 'Same recording' : 'Recording ${source ?? entry}';
    return '<item id="$entry" parentID="$playlistId" restricted="${entry == restrictedEntry ? 1 : 0}"'
        '${source == null ? '' : ' refID="$source"'}><dc:title>$title</dc:title>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class></item>';
  }

  String _contents(String id) => folderContents[id] ?? switch (id) {
      '0' => _folderXml('pc', '0', 'PC Directory'),
      'pc' => _folderXml('Party', 'pc', 'Party') + _folderXml('Private', 'pc', 'Private') +
          _folderXml('Music', 'pc', 'Music'),
      'Private' || 'Party' when id != emptyFolder => _playlistXml('$id/mix') +
          (shortPages ? _playlistXml('$id/more', title: 'More songs') : ''),
      'Music' when wholeTreeWritable => _folderXml('Empty', 'Music', 'Empty'),
      'Music' => _playlistXml('Music/mix'),
      _ when id.endsWith('/mix') => entries.map((entry) => _entryXml(id, entry)).join(),
      _ => '',
    };

  @override
  Future<BrowseResult> browse(String id, {int start = 0, int count = 200, String filter = '*', String sort = ''}) async {
    browseRequests.add((id, start));
    if (id == browseFailure) throw StateError('Folder temporarily unavailable');
    if (reading != null && (readingFolder == null || readingFolder == id)) await reading!.future;
    final children = fixtures.didl([_contents(id)], serverUdn: 'uuid:test');
    return fixtures.browsePage(children, start, shortPages ? 1 : count);
  }

  @override
  Future<String> searchCapabilities() async => 'dc:title';

  @override
  Future<BrowseResult> search(String containerId, String criteria, {int start = 0, int count = 200}) =>
      browse('album', start: start, count: count);

  @override
  Future<String> createFolder(String parentId, String title) async {
    writes.add(('mkdir', parentId, title));
    if (writeError case final error?) throw error;
    final id = 'folder-${writes.length}';
    folderContents[parentId] = _contents(parentId) + _folderXml(id, parentId, title, writable: true);
    return id;
  }

  @override
  Future<String> createPlaylist(String folderId, String title) async {
    writes.add(('create', folderId, title));
    final id = '$folderId/new';
    folderContents[folderId] = _contents(folderId) + _playlistXml(id, title: title);
    return id;
  }

  @override
  Future<String> addToPlaylist(String playlistId, String trackId) async {
    writes.add(('append', playlistId, trackId));
    if (appending != null) await appending!.future;
    if (refuseAppend) throw UpnpActionException('CreateReference', code: 713);
    final id = 'reference-${writes.length}';
    entries.insert(prependReferences ? 0 : entries.length, id);
    sources[id] = trackId;
    if (trackId == lostAppendReply) throw TimeoutException('Lost CreateReference response');
    return id;
  }

  @override
  Future<void> updatePlaylist(String playlistId, List<String> expectedOrder, List<String> newOrder,
      {bool reorderOnly = false}) async {
    expect(actions, contains(reorderOnly ? ContentDirectory.reorderPlaylistAction : ContentDirectory.updatePlaylistAction));
    if (reorderOnly) expect(newOrder, unorderedEquals(expectedOrder));
    writes.add((playlistId, expectedOrder.join(','), newOrder.join(',')));
    if (writeError case final error?) throw error;
    entries.replaceRange(0, entries.length, newOrder);
  }

  @override
  Future<void> renamePlaylist(String playlistId, String currentTitle, String newTitle) async {
    writes.add((playlistId, currentTitle, newTitle));
    if (writeError case final error?) throw error;
  }

  @override
  Future<void> destroyObject(String objectId) async {
    writes.add(('delete', objectId, ''));
    if (writeError case final error?) throw error;
    if (objectId == 'Private/mix') {
      entries.clear();
    } else {
      if (!entries.remove(objectId)) throw StateError('Unknown playlist occurrence $objectId');
      afterRemoval?.call();
    }
  }
}

class _Registry extends Fake implements DeviceRegistry {
  late MediaServer source;

  @override
  MediaServer? server(String udn) => udn == source.udn ? source : null;
}

class _Services extends Fake with AppPreferences implements AppServices {
  @override
  final fixtures.LibraryTestPlayer player = fixtures.LibraryTestPlayer();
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
  final registry = _Registry();
  late _Services app;

  DidlItem sourceTrack(MediaServer source) => fixtures.didl([
      '<item id="42"><dc:title>Track</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class></item>'],
      serverUdn: source.udn).single as DidlItem;

  String deviceXml({required bool gerbera, required bool subsonic, required String udn, String services = ''}) =>
      '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
      '<UDN>$udn</UDN><friendlyName>Server</friendlyName>'
      '${gerbera ? "<modelName>Gerbera</modelName><manufacturer>Gerbera Contributors</manufacturer>" : ""}'
      '${subsonic ? "<modelName>Subsonic bridge</modelName><manufacturer>Minstrel</manufacturer>" : ""}'
      '$services</device></root>';

  MediaServer makeServer({required bool gerbera, bool subsonic = false, String udn = 'uuid:test'}) => MediaServer(
    UpnpDevice.parseAll(deviceXml(gerbera: gerbera, subsonic: subsonic, udn: udn), Uri.parse('http://server/')).single,
    directory,
  );

  Future<MediaServer> discoverHomeServer({required bool subsonic, required List<String> calls,
      String control = 'ctl/cds', String scpd = 'cds.xml'}) async {
    final location = Uri.parse('http://127.0.0.1:47380/h/home/u/127.0.0.1:7445/d/music/description.xml');
    final discovery = DeviceRegistry(MockClient((request) async {
      if (request.method == 'GET' && request.url == location) {
        final services = '<serviceList><service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>'
            '<SCPDURL>$scpd</SCPDURL><controlURL>$control</controlURL></service></serviceList>';
        return http.Response(deviceXml(gerbera: !subsonic, subsonic: subsonic, udn: 'uuid:test', services: services), 200);
      }
      if (request.method == 'GET' && request.url == location.resolve(scpd)) {
        calls.add('SCPD');
        final names = {'Browse', ...directory.actions}.map((name) => '<action><name>$name</name></action>').join();
        return http.Response('<scpd><actionList>$names</actionList></scpd>', 200);
      }
      final action = request.headers['soapaction']?.split('#').last.replaceAll('"', '') ?? request.method;
      calls.add(action);
      expect(request.url, location.resolve('ctl/cds'));
      expect(request.body, contains('<ObjectID>playlist/mix</ObjectID>'));
      if (action == ContentDirectory.renamePlaylistAction || action == ContentDirectory.deletePlaylistAction) {
        return http.Response('<Envelope><${action}Response/></Envelope>', 200);
      }
      if (action != 'Browse') throw StateError('Unexpected $action');
      final children = wrapDidlLite(directory._contents('playlist/mix'));
      return http.Response('<Envelope><BrowseResponse><Result><![CDATA[$children]]></Result>'
          '<TotalMatches>${directory.entries.length}</TotalMatches></BrowseResponse></Envelope>', 200);
    }));
    addTearDown(discovery.dispose);
    expect(await discovery.setHomeServers('home', 'Music room', [location]), isEmpty);
    return discovery.homeServers('home').single;
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    app = _Services(await SharedPreferences.getInstance(), registry);
    AppServices.instance = app;
    addTearDown(app.player.dispose);
  });
  setUp(() async {
    await app.prefs.clear();
    await app.serverPlaylists.setEnabled(true);
    directory = _Directory();
    server = makeServer(gerbera: true);
    registry.source = server;
    track = sourceTrack(server);
  });

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  Future<void> trackList(WidgetTester tester, {bool search = false}) async {
    directory.folderContents['album'] = [
      fixtures.track('42', 'Song Z'),
      fixtures.track('17', 'Song A'),
      fixtures.track('29', 'Song M'),
      fixtures.track('film', 'Film', cls: 'object.item.videoItem.movie'),
    ].join();
    await tester.pumpWidget(MaterialApp(home: search ? SearchPage(server: server) :
        BrowsePage(server: server, containerId: 'album', title: 'Album')));
    await tester.pumpAndSettle();
    if (search) {
      await tester.enterText(find.byType(TextField), 'Song');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
    }
  }

  Finder folderRow(String title) => find.widgetWithText(ListTile, title);

  Future<void> up(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Up one level'));
    await tester.pumpAndSettle();
  }

  Future<void> nameNewFolder(WidgetTester tester, String title) async {
    await tap(tester, 'New folder');
    expect(find.text('Folder name'), findsOneWidget);
    await tester.enterText(find.byType(TextField), title);
    await tester.pump();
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

  Future<void> choosePlaylist(WidgetTester tester, String option) async {
    await tester.tap(find.byType(DropdownButtonFormField<DidlContainer>));
    await tester.pumpAndSettle();
    await tester.tap(find.text(option).hitTestable().first);
    await tester.pumpAndSettle();
  }

  DidlContainer? selectedPlaylist(WidgetTester tester) =>
      tester.widget<DropdownButton<DidlContainer>>(find.byType(DropdownButton<DidlContainer>)).value;

  Future<void> open(WidgetTester tester, String folder) async {
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Select a folder'), findsOneWidget);
    expect(selectedPlaylist(tester), isNull);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNull);
    await tap(tester, folder);
  }

  Future<void> rememberMix(WidgetTester tester) async {
    await open(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
  }

  Future<void> editMenu(WidgetTester tester, {bool optIn = true, MediaServer? target,
      String id = 'Private/mix', String? parent, bool restricted = false, VoidCallback? onChanged}) async {
    await app.serverPlaylists.setEnabled(optIn);
    final playlist = fixtures.didl([_playlistXml(id, parent: parent, restricted: restricted)]).single as DidlContainer;
    final source = target ?? server;
    if (onChanged != null) {
      final subscription = source.changesToPlaylistFolder(playlist.id).listen((_) => onChanged());
      addTearDown(subscription.cancel);
    }
    await launch(tester, (context) {
      final action = serverPlaylistMenu(context, source, playlist);
      showDialog<void>(context: context, builder: (_) => SimpleDialog(children: [?action]));
    });
  }

  Future<void> edit(WidgetTester tester, {VoidCallback? onDeleted}) async {
    await editMenu(tester, onChanged: onDeleted);
    await tap(tester, 'Edit playlist');
  }

  Future<void> move(WidgetTester tester, String id, String pastId) async {
    final start = tester.getCenter(find.byKey(ValueKey('drag-$id')));
    final target = tester.getCenter(find.byKey(ValueKey('drag-$pastId')));
    final direction = (target.dy - start.dy).sign;
    final end = target + Offset(0, 5 * direction);
    final gesture = await tester.startGesture(start);
    await tester.pump();
    for (var step = 1; step <= 12; step++) {
      await gesture.moveTo(Offset.lerp(start, end, step / 12)!);
      await tester.pump(const Duration(milliseconds: 45));
    }
    await gesture.up();
    await tester.pumpAndSettle();
  }

  List<String> visibleOrder(WidgetTester tester) => [...directory.entries]
    ..sort((a, b) => tester.getTopLeft(find.byKey(ValueKey(a))).dy.compareTo(
        tester.getTopLeft(find.byKey(ValueKey(b))).dy));

  Future<void> moveToIndex(WidgetTester tester, int from, int to) async {
    final list = tester.widget<ReorderableListView>(find.byType(ReorderableListView));
    list.onReorderItem!(from, to);
    await tester.pump();
  }

  Future<void> removeTracks(WidgetTester tester, Iterable<String> ids) async {
    for (final id in ids) {
      await tester.tap(find.byKey(ValueKey('remove-$id')));
      await tester.pumpAndSettle();
    }
  }

  testWidgets('multiple moves preserve individual occurrences and prefer native reorder', (tester) async {
    directory.actions.addAll([ContentDirectory.reorderPlaylistAction, ContentDirectory.deletePlaylistAction]);
    directory.shortPages = true;
    await edit(tester);
    expect(find.text('Same recording'), findsNWidgets(2));
    expect(find.text('Recording 17'), findsOneWidget);
    expect(find.text('Recording 29'), findsOneWidget);
    expect(find.byTooltip('Delete playlist'), findsOneWidget);
    expect(find.byKey(const ValueKey('remove-101')), findsNothing);
    await move(tester, '101', '103');
    final first = visibleOrder(tester);
    expect(first, isNot(directory.entries));
    await move(tester, '104', '101');
    final second = visibleOrder(tester);
    expect(second, isNot(first));
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes, [('Private/mix', '101,102,103,104', second.join(','))]);
  });

  testWidgets('dragging a selection moves it as a block in playlist order until Save', (tester) async {
    directory.actions.add(ContentDirectory.reorderPlaylistAction);
    await edit(tester);
    // Select the two occurrences of the same recording in reverse click order.
    for (final id in ['103', '101']) {
      final checkbox = find.byKey(ValueKey('select-$id'));
      await tester.tap(checkbox);
      await tester.pump();
      expect(tester.widget<Checkbox>(checkbox).value, isTrue);
    }
    await move(tester, '103', '104');
    expect(visibleOrder(tester), ['102', '104', '101', '103']);
    await move(tester, '101', '102');
    expect(visibleOrder(tester), ['101', '103', '102', '104']);
    // A drag on an unselected row still moves just that row.
    await move(tester, '104', '101');
    expect(visibleOrder(tester), ['104', '101', '103', '102']);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes, [('Private/mix', '101,102,103,104', '104,101,103,102')]);
  });

  testWidgets('another server uses standard reordering even when it lists the Gerbera extension', (tester) async {
    registry.source = server = makeServer(gerbera: false);
    directory.actions.addAll([ContentDirectory.deletePlaylistAction, ContentDirectory.reorderPlaylistAction,
      ContentDirectory.updatePlaylistAction]);
    directory.shortPages = true;
    await edit(tester);
    await moveToIndex(tester, 3, 0);
    expect(visibleOrder(tester), ['104', '101', '102', '103']);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes.take(3), [
      ('append', 'Private/mix', '42'),
      ('append', 'Private/mix', '17'),
      ('append', 'Private/mix', '42'),
    ]);
    expect(directory.writes.skip(3), unorderedEquals([
      ('delete', '101', ''), ('delete', '102', ''), ('delete', '103', ''),
    ]));
    expect(directory.entries, ['104', 'reference-1', 'reference-2', 'reference-3']);
    expect(directory.entries.map((id) => directory.sources[id]), ['29', '42', '17', '42']);
    expect(find.text('Save'), findsNothing);
  });

  testWidgets('a native save moves and removes occurrences together, including the final entry', (tester) async {
    directory.actions.add(ContentDirectory.updatePlaylistAction);
    await edit(tester);
    await removeTracks(tester, ['103']);
    expect(find.text('Same recording'), findsOneWidget);
    await moveToIndex(tester, 2, 0);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes, [('Private/mix', '101,102,103,104', '104,101,102')]);

    await tap(tester, 'Open');
    await tap(tester, 'Edit playlist');
    await removeTracks(tester, directory.entries);
    expect(find.text('Empty playlist'), findsOneWidget);
    expect(directory.writes, hasLength(1));
    await tap(tester, 'Save');
    expect(directory.writes.last, ('Private/mix', '104,101,102', ''));
    expect(directory.entries, isEmpty);
  });

  testWidgets('standard Save retains the correct duplicate and verifies a combined move and removal', (tester) async {
    registry.source = server = makeServer(gerbera: false);
    directory.actions.addAll([ContentDirectory.deletePlaylistAction, ContentDirectory.updatePlaylistAction]);
    await edit(tester);
    await removeTracks(tester, ['101']);
    await moveToIndex(tester, 1, 0);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes, [('append', 'Private/mix', '17'), ('append', 'Private/mix', '29'),
      ('delete', '104', ''), ('delete', '102', ''), ('delete', '101', '')]);
    expect(directory.entries, ['103', 'reference-1', 'reference-2']);
  });

  testWidgets('DestroyObject alone can remove one occurrence or empty a safe reference playlist', (tester) async {
    directory.actions
      ..remove(ContentDirectory.createReferenceAction)
      ..add(ContentDirectory.deletePlaylistAction);
    await edit(tester);
    expect(find.byKey(const ValueKey('drag-101')), findsNothing);
    await removeTracks(tester, ['103']);
    await tap(tester, 'Save');
    expect(directory.writes, [('delete', '103', '')]);
    expect(directory.entries, ['101', '102', '104']);
    await tap(tester, 'Open');
    await tap(tester, 'Edit playlist');
    await removeTracks(tester, directory.entries);
    await tap(tester, 'Save');
    expect(directory.entries, isEmpty);
    expect(directory.writes.skip(1), [('delete', '104', ''), ('delete', '102', ''), ('delete', '101', '')]);
  });

  for (final unsafe in ['restricted entry', 'missing refID', 'refID identifies another entry']) {
    testWidgets('standard reorder stays unavailable for $unsafe', (tester) async {
      directory.actions.add(ContentDirectory.deletePlaylistAction);
      switch (unsafe) {
        case 'restricted entry':
          directory.restrictedEntry = '103';
        case 'missing refID':
          directory.sources.remove('103');
        default:
          directory.sources['103'] = '101';
      }
      await edit(tester);
      expect(find.byKey(const ValueKey('drag-101')), findsNothing);
      expect(find.byKey(const ValueKey('remove-101')), findsNothing);
      expect(find.text('Save'), findsNothing);
      expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.delete_outline)).onPressed, isNotNull);
      expect(directory.writes, isEmpty);
    });
  }

  testWidgets('standard reorder detects a changed source under the same occurrence ID before writing', (tester) async {
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    await edit(tester);
    await move(tester, '101', '103');
    directory.sources['103'] = '99';
    await tap(tester, 'Save');
    expect(find.textContaining('changed on the server'), findsOneWidget);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Reload');
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNull);
    expect(directory.writes, isEmpty);
  });

  testWidgets('a server that prepends references keeps every original playlist occurrence', (tester) async {
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    directory.prependReferences = true;
    await edit(tester);
    final oldIds = [...directory.entries];
    await move(tester, '104', '101');
    await tap(tester, 'Save');
    expect(find.text('Reload'), findsOneWidget);
    expect(directory.writes, isNotEmpty);
    expect(directory.writes.map((write) => write.$1), everyElement('append'));
    expect(directory.entries, containsAllInOrder(oldIds));
  });

  testWidgets('a lost removal reply stops standard writes and reloads the actual occurrences', (tester) async {
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    directory.afterRemoval = () => throw StateError('Lost reply after removal');
    await edit(tester);
    await moveToIndex(tester, 3, 0);
    await tap(tester, 'Save');
    expect(find.text('Reload'), findsOneWidget);
    final saveButtons = tester.widgetList<TextButton>(find.widgetWithText(TextButton, 'Save'));
    expect(saveButtons.map((button) => button.onPressed), everyElement(isNull));
    expect(directory.writes.where((write) => write.$1 == 'append'), hasLength(3));
    final removed = directory.writes.where((write) => write.$1 == 'delete').single.$2;
    expect(directory.entries, isNot(contains(removed)));
    final writesBeforeReload = [...directory.writes];
    directory.afterRemoval = null;
    for (final reload in [false, true]) {
      if (reload) await tap(tester, 'Reload');
      await tap(tester, 'Intended order');
      final rows = find.descendant(of: find.byType(AlertDialog), matching: find.byType(ListTile));
      expect(tester.widgetList<ListTile>(rows).map((tile) => (tile.title as Text).data),
          ['Recording 29', 'Same recording', 'Recording 17', 'Same recording']);
      await tap(tester, 'Close');
      expect(directory.writes, writesBeforeReload);
    }
    expect(find.byKey(ValueKey(removed)), findsNothing);
    expect(tester.widget<ReorderableListView>(find.byType(ReorderableListView)).itemCount, directory.entries.length);
    expect(find.byKey(ValueKey(directory.entries.first)), findsOneWidget);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNull);
    final targetSources = [directory.entries[1], directory.entries.first, ...directory.entries.skip(2)]
        .map((id) => directory.sources[id]).toList();
    await moveToIndex(tester, 1, 0);
    await tap(tester, 'Save');
    expect(find.text('Reload'), findsNothing);
    expect(find.text('Save'), findsNothing);
    expect(directory.entries.map((id) => directory.sources[id]), targetSources);
  });

  testWidgets('reassigned child IDs after one removal stop all further destruction', (tester) async {
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    final oldIds = directory.entries.toSet();
    directory.afterRemoval = () {
      for (final id in directory.entries.where(oldIds.contains)) {
        directory.sources[id] = 'reassigned-$id';
      }
    };
    await edit(tester);
    await move(tester, '104', '101');
    await tap(tester, 'Save');
    expect(find.textContaining('save may be incomplete'), findsOneWidget);
    expect(directory.writes.where((write) => write.$1 == 'delete'), hasLength(1));
    expect(directory.entries.where(oldIds.contains), hasLength(3));
  });

  testWidgets('cancelling a draft and cancelling deletion keep the file intact', (tester) async {
    directory.actions.addAll([ContentDirectory.updatePlaylistAction, ContentDirectory.deletePlaylistAction]);
    var removed = false;
    await edit(tester, onDeleted: () => removed = true);
    await move(tester, '101', '103');
    await removeTracks(tester, ['103']);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNotNull);
    await tester.tap(find.byTooltip('Delete playlist'));
    await tester.pumpAndSettle();
    expect(find.textContaining('“Mix”'), findsOneWidget);
    await tap(tester, 'Cancel');
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    expect(directory.writes, isEmpty);
    expect(directory.entries, ['101', '102', '103', '104']);
    expect(removed, isFalse);
  });

  testWidgets('deletion alone is available for an empty playlist and requires confirmation', (tester) async {
    directory.actions.remove('CreateReference');
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    directory.entries.clear();
    var removed = false;
    await editMenu(tester, onChanged: () => removed = true);
    await tap(tester, 'Delete playlist');
    await tap(tester, 'Cancel');
    expect(directory.writes, isEmpty);
    expect(removed, isFalse);
    await tap(tester, 'Open');
    await tap(tester, 'Delete playlist');
    await tap(tester, 'Delete');
    expect(directory.writes, [('delete', 'Private/mix', '')]);
    expect(removed, isTrue);
  });

  for (final conflict in [true, false]) {
    testWidgets('a ${conflict ? "conflict" : "lost reply"} requires a fresh read before another write', (tester) async {
      directory.actions.add(ContentDirectory.updatePlaylistAction);
      directory.writeError = conflict
          ? UpnpActionException(ContentDirectory.updatePlaylistAction, code: 800)
          : Exception('Lost reply');
      await edit(tester);
      expect(find.byTooltip('Delete playlist'), findsNothing);
      await move(tester, '101', '103');
      await removeTracks(tester, ['103']);
      await tap(tester, 'Save');
      expect(find.textContaining(conflict ? 'changed on the server' : 'Could not confirm'), findsOneWidget);
      await tap(tester, 'Save');
      directory.entries.removeLast();
      await tap(tester, 'Reload');
      expect(find.text('Same recording'), findsNWidgets(2));
      expect(find.text('Recording 17'), findsOneWidget);
      expect(find.text('Recording 29'), findsNothing);
      expect(directory.writes, hasLength(1));
    });
  }

  testWidgets('a slow read can be cancelled without starting the next page', (tester) async {
    directory.actions.add(ContentDirectory.reorderPlaylistAction);
    directory.shortPages = true;
    directory.reading = Completer<void>();
    await editMenu(tester);
    await tester.tap(find.text('Edit playlist'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    directory.reading!.complete();
    await tester.pump();
    expect(directory.browseRequests, [('Private/mix', 0)]);
    expect(directory.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unsupported order restores the original list and still allows confirmed deletion', (tester) async {
    directory.actions.addAll([ContentDirectory.reorderPlaylistAction, ContentDirectory.deletePlaylistAction]);
    directory.writeError = UpnpActionException(ContentDirectory.reorderPlaylistAction, code: 801);
    await edit(tester);
    await move(tester, '101', '103');
    await tap(tester, 'Save');
    expect(find.text('The server cannot edit this playlist format.'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    expect(tester.getTopLeft(find.byKey(const ValueKey('101'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('102'))).dy));
    directory.writeError = null;
    await tester.tap(find.byTooltip('Delete playlist'));
    await tester.pumpAndSettle();
    expect(directory.writes, hasLength(1));
    await tap(tester, 'Delete');
    expect(directory.writes.last, ('delete', 'Private/mix', ''));
  });

  testWidgets('rename pre-fills the title and sends only a confirmed change to the selected playlist', (tester) async {
    directory.actions.add(ContentDirectory.renamePlaylistAction);
    var changed = 0;
    await editMenu(tester, onChanged: () => changed++);
    await tap(tester, 'Rename playlist…');
    final field = find.byType(TextFormField);
    final apply = find.widgetWithText(FilledButton, 'Rename');
    expect(tester.widget<TextFormField>(field).initialValue, 'Mix');
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    await tester.enterText(field, '  ');
    await tester.pump();
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    await tap(tester, 'Cancel');
    expect(directory.writes, isEmpty);
    expect(changed, 0);

    await tap(tester, 'Open');
    await tap(tester, 'Rename playlist…');
    await tester.enterText(field, 'Taken');
    await tester.pump();
    directory.writeError = UpnpActionException(ContentDirectory.renamePlaylistAction, code: 703);
    await tap(tester, 'Rename');
    expect(find.textContaining('already in use'), findsOneWidget);
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    directory.writeError = null;
    await tester.enterText(field, '  Hörprobe & Gäste  ');
    await tester.pump();
    await tap(tester, 'Rename');
    expect(directory.writes, [('Private/mix', 'Mix', 'Taken'), ('Private/mix', 'Mix', 'Hörprobe & Gäste')]);
    expect(changed, 1);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('a stale title refreshes the playlist without replaying the rename', (tester) async {
    directory.actions.add(ContentDirectory.renamePlaylistAction);
    directory.writeError = UpnpActionException(ContentDirectory.renamePlaylistAction, code: 702);
    var changed = false;
    await editMenu(tester, onChanged: () => changed = true);
    await tap(tester, 'Rename playlist…');
    await tester.enterText(find.byType(TextFormField), 'Next');
    await tester.pump();
    await tap(tester, 'Rename');
    expect(directory.writes, [('Private/mix', 'Mix', 'Next')]);
    expect(changed, isTrue);
    expect(find.textContaining('name changed on the server'), findsOneWidget);
  });

  for (final access in ['writable', 'restricted playlist', 'read-only account', 'rename only', 'ordinary proxy',
    'favorites', 'other home control', 'other origin SCPD']) {
    testWidgets('playlist actions through a paired home: $access', (tester) async {
      directory.actions.addAll([ContentDirectory.deletePlaylistAction, ContentDirectory.renamePlaylistAction]);
      if (access == 'read-only account') directory.actions.clear();
      if (access == 'rename only') directory.actions.remove(ContentDirectory.deletePlaylistAction);
      final calls = <String>[];
      final target = await discoverHomeServer(subsonic: access != 'ordinary proxy', calls: calls,
          control: access == 'other home control' ? '/h/other/u/127.0.0.1:7445/d/music/ctl/cds' : 'ctl/cds',
          scpd: access == 'other origin SCPD' ? 'http://127.0.0.1:9999/h/home/u/127.0.0.1:7445/d/music/cds.xml' : 'cds.xml');
      await editMenu(tester, target: target, id: access == 'favorites' ? 'starred' : 'playlist/mix',
          parent: 'playlists', restricted: access == 'restricted playlist');
      final writable = access == 'writable';
      expect(find.text('Edit playlist'), writable ? findsOneWidget : findsNothing);
      expect(find.text('Delete playlist'), writable ? findsOneWidget : findsNothing);
      expect(find.text('Rename playlist…'), writable || access == 'rename only' ? findsOneWidget : findsNothing);
      expect(calls, ['writable', 'read-only account', 'rename only'].contains(access) ? ['SCPD'] : isEmpty);
      if (writable) {
        await tap(tester, 'Edit playlist');
        await removeTracks(tester, ['103']);
        expect(find.text('Same recording'), findsOneWidget);
        await tester.tap(find.byTooltip('Cancel'));
        await tester.pumpAndSettle();
        expect(calls, ['SCPD', 'Browse']);
        await tap(tester, 'Open');
        await tap(tester, 'Rename playlist…');
        await tester.enterText(find.byType(TextFormField), 'Evening');
        await tester.pump();
        await tap(tester, 'Rename');
        await tap(tester, 'Open');
        await tap(tester, 'Delete playlist');
        expect(calls, ['SCPD', 'Browse', 'UpdateObject']);
        await tap(tester, 'Delete');
        expect(calls, ['SCPD', 'Browse', 'UpdateObject', 'DestroyObject']);
      }
    });
  }

  for (final blocked in ['off', 'restricted', 'home', 'via', 'public', 'unsupported']) {
    testWidgets('playlist editor stays hidden for $blocked', (tester) async {
      if (blocked == 'public') directory = _Directory(host: 'player.example.org');
      if (blocked != 'unsupported') {
        directory.actions.addAll([ContentDirectory.deletePlaylistAction, ContentDirectory.renamePlaylistAction]);
      }
      final target = MediaServer(server.device, directory,
          homeId: blocked == 'home' ? 'remote' : null, via: blocked == 'via' ? 'remote' : null);
      await editMenu(tester, target: target, optIn: blocked != 'off', restricted: blocked == 'restricted');
      expect(find.text('Edit playlist'), findsNothing);
      expect(find.text('Delete playlist'), findsNothing);
      expect(find.text('Rename playlist…'), findsNothing);
      expect(directory.probes, blocked == 'unsupported' ? 1 : 0);
    });
  }

  testWidgets('track info offers server playlists only after opt-in and advertised support', (tester) async {
    await app.serverPlaylists.setEnabled(false);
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
    await choosePlaylist(tester, 'Mix');
    expect(directory.writes, isEmpty);
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Party/mix', '42')]);
  });

  for (final search in [false, true]) {
    testWidgets('batch append from ${search ? "Navidrome search" : "Gerbera browse"} uses displayed order', (tester) async {
      if (search) {
        server = makeServer(gerbera: false, subsonic: true);
        directory.folderContents['0'] = directory._folderXml('playlists', '0', 'Playlists', writable: true);
      }
      await trackList(tester, search: search);
      await tap(tester, 'Select tracks');
      if (!search) {
        final film = find.descendant(of: find.widgetWithText(ItemTile, 'Film'), matching: find.byType(Checkbox));
        expect(tester.widget<Checkbox>(film).onChanged, isNull);
      }
      await tap(tester, 'Song M');
      await tap(tester, 'Song Z');
      expect(find.text('2 selected'), findsOneWidget);
      await tap(tester, 'Add to playlist');
      await tap(tester, 'Cancel');
      expect(find.text('2 selected'), findsOneWidget);
      expect(directory.writes, isEmpty);
      await tap(tester, 'Add to playlist');
      expect(find.text('2 tracks selected'), findsOneWidget);
      if (search) {
        expect(find.text('Destination folder'), findsNothing);
        await tap(tester, 'New');
        await tester.enterText(find.byType(TextFormField), 'Road');
        await tester.pump();
        await tap(tester, 'Create and add');
        expect(directory.writes, [('create', 'playlists', 'Road'), ('append', 'playlists/new', '42'),
          ('append', 'playlists/new', '29')]);
      } else {
        await tap(tester, 'Private');
        await choosePlaylist(tester, 'Mix');
        await tap(tester, 'Add');
        expect(directory.writes, [('append', 'Private/mix', '42'), ('append', 'Private/mix', '29')]);
      }
      expect(find.text('Select tracks'), findsOneWidget);
      expect(find.byType(Checkbox), findsNothing);
    });
  }

  testWidgets('batch append preserves only unsent tracks after a lost reply', (tester) async {
    directory.lostAppendReply = '17';
    await trackList(tester);
    await tap(tester, 'Select tracks');
    for (final title in ['Song M', 'Song A', 'Song Z']) {
      await tap(tester, title);
    }
    await tap(tester, 'Add to playlist');
    await tap(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(find.textContaining('Confirmed 1 of 3 tracks in “Mix”. Check whether “Song A”'), findsOneWidget);
    expect(find.text('1 selected'), findsOneWidget);
    expect(directory.writes, [('append', 'Private/mix', '42'), ('append', 'Private/mix', '17')]);
    await tap(tester, 'Add to playlist');
    expect(selectedPlaylist(tester)?.id, 'Private/mix');
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Private/mix', '42'), ('append', 'Private/mix', '17'),
      ('append', 'Private/mix', '29')]);
    expect(find.text('Select tracks'), findsOneWidget);
  });

  testWidgets('batch selection requires opt-in and CreateReference on the displayed server', (tester) async {
    await app.serverPlaylists.setEnabled(false);
    await trackList(tester);
    expect(find.text('Select tracks'), findsNothing);
    expect(directory.probes, 0);
    directory.actions.remove('CreateReference');
    await app.serverPlaylists.setEnabled(true);
    await tester.pumpAndSettle();
    expect(find.text('Select tracks'), findsNothing);
    expect(directory.probes, isPositive);
    expect(directory.writes, isEmpty);
  });

  testWidgets('changing folders clears the selection and adds only to the confirmed Mix', (tester) async {
    await open(tester, 'Party');
    await choosePlaylist(tester, 'Mix');
    await up(tester);
    await tap(tester, 'Private');
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
    await choosePlaylist(tester, 'Mix');
    expect(directory.writes, isEmpty);
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
    expect(find.text('Added “Track” to “Mix”'), findsOneWidget);
    directory.folderContents['Private'] = _playlistXml('Private/other') + _playlistXml('Private/mix');
    await app.prefs.reload();
    await tap(tester, 'Open');
    expect(find.textContaining(RegExp(r'Private$')), findsOneWidget);
    expect(selectedPlaylist(tester)?.id, 'Private/mix');
    await up(tester);
    await tap(tester, 'Party');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Cancel');
    await tap(tester, 'Open');
    expect(selectedPlaylist(tester)?.id, 'Private/mix');
    expect(directory.writes, hasLength(1));
    await tap(tester, 'Cancel');

    server = makeServer(gerbera: true, udn: 'uuid:other');
    await tap(tester, 'Open');
    expect(find.byType(AlertDialog), findsNothing);
    track = sourceTrack(server);
    await tap(tester, 'Open');
    expect(find.text('Select a folder'), findsOneWidget);
    expect(selectedPlaylist(tester), isNull);
  });

  for (final (change, contents, eligible) in [
    ('deleted playlist', {'Private': ''}, null),
    ('restricted playlist', {'Private': _playlistXml('Private/mix', restricted: true)}, null),
    ('different playlist parent', {'Private': _playlistXml('Private/mix', parent: 'Party')}, null),
    ('renamed playlist', {'Private': _playlistXml('Private/mix', title: 'Renamed')}, 'Private/mix'),
    ('moved playlist with a same-title replacement', {
      'Private': _playlistXml('Private/new'),
      'Party': _playlistXml('Private/mix', parent: 'Party'),
    }, 'Private/new'),
  ]) {
    testWidgets('a $change keeps the confirmed folder and offers its writable playlists', (tester) async {
      await rememberMix(tester);
      directory.folderContents.addAll(contents);
      directory.shortPages = true;
      directory.folderContents['Private'] = _playlistXml('Private/first', title: 'First') +
          contents['Private']! + _playlistXml('Private/last', title: 'Last');
      await tap(tester, 'Open');
      expect(find.textContaining(RegExp(r'Private$')), findsOneWidget);
      expect(selectedPlaylist(tester), isNull);
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
      expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNotNull);
      final playlists = tester.widget<DropdownButton<DidlContainer>>(find.byType(DropdownButton<DidlContainer>));
      expect(playlists.items!.map((item) => item.value!.id), ['Private/first', ?eligible, 'Private/last']);
      expect(directory.writes, hasLength(1));
      await choosePlaylist(tester, 'Last');
      await tap(tester, 'Add');
      expect(directory.writes, [('append', 'Private/mix', '42'), ('append', 'Private/last', '42')]);
    });
  }

  testWidgets('a remembered folder that becomes empty still offers playlist creation', (tester) async {
    await rememberMix(tester);
    directory.emptyFolder = 'Private';
    await tap(tester, 'Open');
    expect(find.textContaining(RegExp(r'Private$')), findsOneWidget);
    expect(find.text('No writable playlists here'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
    await tap(tester, 'New');
    expect(find.byType(TextFormField), findsOneWidget);
    expect(directory.writes, [('append', 'Private/mix', '42')]);
  });

  for (final (change, update) in <(String, void Function())>[
    ('deleted folder', () => directory.folderContents['pc'] = directory._folderXml('Party', 'pc', 'Party')),
    ('replacement folder with the same name', () =>
        directory.folderContents['pc'] = directory._folderXml('replacement', 'pc', 'Private', writable: true)),
    ('renamed folder', () => directory.folderContents['pc'] = directory._folderXml('Private', 'pc', 'Renamed')),
    ('restricted folder', () =>
        directory.folderContents['pc'] = directory._folderXml('Private', 'pc', 'Private', writable: false)),
    ('different folder parent', () =>
        directory.folderContents['pc'] = directory._folderXml('Private', 'Other', 'Private')),
    ('moved folder', () {
      directory.folderContents['pc'] = directory._folderXml('Music', 'pc', 'Music');
      directory.folderContents['Music'] = directory._folderXml('Private', 'Music', 'Private');
    }),
    ('renamed ancestor', () => directory.folderContents['0'] = directory._folderXml('pc', '0', 'Renamed')),
  ]) {
    testWidgets('a $change leaves both destination fields empty', (tester) async {
      await rememberMix(tester);
      update();
      await tap(tester, 'Open');
      expect(find.text('Select a folder'), findsOneWidget);
      expect(selectedPlaylist(tester), isNull);
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
      expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNull);
      expect(directory.writes, hasLength(1));
    });
  }

  testWidgets('an older preference without ancestor titles leaves both fields empty', (tester) async {
    await app.prefs.setStringList('playlistDestination./uuid%3Atest', ['Private', 'Mix', 'Private/mix', 'pc', 'Private']);
    await open(tester, 'Private');
    expect(selectedPlaylist(tester), isNull);
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    await tap(tester, 'Open');
    expect(find.textContaining(RegExp(r'Private$')), findsOneWidget);
    expect(selectedPlaylist(tester)?.id, 'Private/mix');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
  });

  testWidgets('leaving a remembered folder while it loads keeps the newly opened folder', (tester) async {
    await rememberMix(tester);
    directory.readingFolder = 'Private';
    directory.reading = Completer<void>();
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining(RegExp(r'Private$')), findsOneWidget);
    await tester.tap(find.byTooltip('Up one level'));
    await tester.pump();
    await tester.tap(folderRow('Party'));
    await tester.pump();
    directory.reading!.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining(RegExp(r'Party$')), findsOneWidget);
    expect(selectedPlaylist(tester), isNull);
    expect(directory.writes, hasLength(1));
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(directory.writes.last, ('append', 'Party/mix', '42'));
  });

  testWidgets('a pending append keeps its dialog open until the server replies', (tester) async {
    directory.appending = Completer<void>();
    await open(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    await tester.tap(find.text('Add'));
    await tester.pump();
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Cancel')).onPressed, isNull);
    await tester.tapAt(const Offset(1, 1));
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(directory.writes, [('append', 'Private/mix', '42')]);
    directory.appending!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Added “Track” to “Mix”'), findsOneWidget);
  });

  testWidgets('only writable folders are offered directly, including an empty target', (tester) async {
    directory.shortPages = true;
    directory.emptyFolder = 'Party';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(folderRow('Party'), findsOneWidget);
    expect(folderRow('Private'), findsOneWidget);
    for (final hidden in ['Server', 'Music', 'PC Directory']) {
      expect(folderRow(hidden), findsNothing);
    }
    await tap(tester, 'Party');
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNotNull);
    await up(tester);
    await tap(tester, 'Private');
    await tap(tester, 'Load more');
    await choosePlaylist(tester, 'More songs');
    await tap(tester, 'Add');
    expect(directory.browseRequests, contains(('Private', 1)));
    expect(directory.writes, [('append', 'Private/more', '42')]);
    directory.browseRequests.clear();
    await tap(tester, 'Open');
    expect(selectedPlaylist(tester)?.id, 'Private/more');
    expect(directory.browseRequests, contains(('Private', 1)));
    expect(directory.writes, hasLength(1));
  });

  testWidgets('the only writable Gerbera folder opens without selecting or remembering a playlist', (tester) async {
    directory.folderContents['0'] = directory._folderXml('1', '0', 'PC Directory');
    directory.folderContents['1'] = directory._folderXml('Private', '1', 'Private');
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('PC Directory / Private'), findsOneWidget);
    expect(selectedPlaylist(tester), isNull);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNotNull);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
    await choosePlaylist(tester, 'Mix');
    await up(tester);
    expect(find.text('Select a folder'), findsOneWidget);
    expect(folderRow('Private'), findsOneWidget);
    await tap(tester, 'Cancel');
    expect(app.lastPlaylistDestination(server), isNull);
    expect(directory.writes, isEmpty);
  });

  testWidgets('a second writable folder below a read-only branch prevents automatic selection', (tester) async {
    directory.shortPages = true;
    directory.folderContents['pc'] = directory._folderXml('Private', 'pc', 'Private');
    directory.folderContents['Private'] = _playlistXml('Private/mix') +
        directory._folderXml('Music', 'Private', 'Music');
    directory.folderContents['Music'] = directory._folderXml('Empty', 'Music', 'Empty');
    await open(tester, 'Private');
    expect(folderRow('Empty'), findsOneWidget);
    expect(directory.writes, isEmpty);
  });

  testWidgets('a Gerbera server with no writable folder leaves the destination empty', (tester) async {
    directory.folderContents['pc'] = '';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('Select a folder'), findsOneWidget);
    expect(find.text('No writable destination folders.'), findsOneWidget);
    expect(selectedPlaylist(tester), isNull);
  });

  testWidgets('an entirely writable tree opens each level through to an empty leaf', (tester) async {
    directory.wholeTreeWritable = true;
    await open(tester, 'Server');
    expect(directory.browseRequests, isNot(contains(('Music', 0))));
    expect(folderRow('Empty'), findsNothing);
    await tap(tester, 'PC Directory');
    await tap(tester, 'Music');
    await tap(tester, 'Empty');
    expect(find.text('Server / PC Directory / Music / Empty'), findsOneWidget);
    await up(tester);
    expect(folderRow('Empty'), findsOneWidget);
    expect(folderRow('Party'), findsNothing);
    await tap(tester, 'Empty');
    await tap(tester, 'New');
    await tester.enterText(find.byType(TextField), 'Deep');
    await tester.pump();
    await tap(tester, 'Create and add');
    expect(directory.writes, [('create', 'Empty', 'Deep'), ('append', 'Empty/new', '42')]);
    await tap(tester, 'Open');
    expect(find.textContaining(RegExp(r'Empty$')), findsOneWidget);
    expect(selectedPlaylist(tester)?.id, 'Empty/new');
    expect(directory.writes, hasLength(2));
  });

  testWidgets('a failed destination search retains the writable folders and can retry', (tester) async {
    directory.folderContents['pc'] = directory._folderXml('Private', 'pc', 'Private') +
        directory._folderXml('Music', 'pc', 'Music');
    directory.browseFailure = 'Music';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('Could not load all destination folders.'), findsOneWidget);
    expect(find.text('Select a folder'), findsOneWidget);
    expect(folderRow('Private'), findsOneWidget);
    directory.browseFailure = null;
    directory.folderContents['Music'] = directory._folderXml('Party', 'Music', 'Party');
    await tap(tester, 'Retry folders');
    expect(find.text('Retry folders'), findsNothing);
    await tap(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    expect(directory.writes, isEmpty);
  });

  testWidgets('the flat Subsonic collection accepts new and existing playlists without a folder choice', (tester) async {
    server = makeServer(gerbera: false, subsonic: true);
    directory.folderContents['0'] = directory._folderXml('playlists', '0', 'Playlists', writable: true);
    directory.folderContents['playlists'] = '';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('Destination folder'), findsNothing);
    expect(find.text('New folder'), findsNothing);
    await tap(tester, 'New');
    await tester.enterText(find.byType(TextField), 'Car');
    await tester.pump();
    await tap(tester, 'Create and add');
    expect(directory.writes, [('create', 'playlists', 'Car'), ('append', 'playlists/new', '42')]);
    await tap(tester, 'Open');
    expect(selectedPlaylist(tester)?.id, 'playlists/new');
    await tap(tester, 'Add');
    expect(directory.writes.last, ('append', 'playlists/new', '42'));
    expect(directory.browseRequests.map((r) => r.$1).toSet(), {'playlists'});
  });

  testWidgets('creates a folder on the server and saves a playlist in that folder', (tester) async {
    directory.folderCreation.add('Private');
    await open(tester, 'Private');
    await nameNewFolder(tester, 'Concerts');
    await tester.tap(find.text('Cancel').hitTestable());
    await tester.pumpAndSettle();
    expect(directory.writes, isEmpty);
    await nameNewFolder(tester, 'Concerts');
    await tap(tester, 'Create');
    expect(directory.writes, [('mkdir', 'Private', 'Concerts')]);
    expect(find.textContaining('Private / Concerts'), findsOneWidget);
    await up(tester);
    await tap(tester, 'Concerts');
    await tap(tester, 'New');
    await tester.enterText(find.byType(TextField), 'Friday');
    await tester.pump();
    await tap(tester, 'Create and add');
    expect(directory.writes, [
      ('mkdir', 'Private', 'Concerts'), ('create', 'folder-1', 'Friday'), ('append', 'folder-1/new', '42'),
    ]);
  });

  for (final createAction in [false, true]) {
    testWidgets('a folder cannot be created without ${createAction ? "the folder class" : "CreateObject"}', (tester) async {
      if (!createAction) {
        directory.actions.remove('CreateObject');
        directory.folderCreation.add('Private');
      }
      await open(tester, 'Private');
      final action = find.text('New folder').hitTestable();
      if (action.evaluate().isNotEmpty) {
        await tester.tap(action);
        await tester.pumpAndSettle();
      }
      expect(find.text('Folder name'), findsNothing);
      expect(directory.writes, isEmpty);
    });
  }

  testWidgets('a refused folder creation keeps the parent and its playlists', (tester) async {
    directory.folderCreation.add('Private');
    directory.writeError = UpnpActionException('CreateObject', code: 713);
    await open(tester, 'Private');
    await nameNewFolder(tester, 'Concerts');
    await tap(tester, 'Create');
    expect(directory.writes, [('mkdir', 'Private', 'Concerts')]);
    expect(folderRow('Concerts'), findsNothing);
    expect(find.textContaining(RegExp(r'Private$')), findsOneWidget);
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(directory.writes.last, ('append', 'Private/mix', '42'));
  });

  testWidgets('going up after a folder fails leaves its error behind', (tester) async {
    directory.browseFailure = 'Party';
    await open(tester, 'Party');
    expect(find.text('Could not load this folder.'), findsOneWidget);
    await up(tester);
    expect(find.text('Could not load this folder.'), findsNothing);
    await tap(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
  });

  testWidgets('equally named writable destinations show their parents and keep separate playlists', (tester) async {
    directory.folderContents.addAll({
      'pc': directory._folderXml('a', 'pc', 'Studio') + directory._folderXml('b', 'pc', 'Home'),
      'a': directory._folderXml('studioMixes', 'a', 'Mixes', writable: true),
      'b': directory._folderXml('homeMixes', 'b', 'Mixes', writable: true),
      'studioMixes': _playlistXml('studioMixes/mix'), 'homeMixes': _playlistXml('homeMixes/mix'),
    });
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    final namesakes = folderRow('Mixes');
    expect(namesakes, findsNWidgets(2));
    expect(find.descendant(of: namesakes, matching: find.textContaining('Studio')), findsOneWidget);
    final home = find.descendant(of: namesakes, matching: find.textContaining('Home'));
    await tester.tap(home);
    await tester.pumpAndSettle();
    expect(find.textContaining('Home / Mixes'), findsOneWidget);
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'homeMixes/mix', '42')]);
  });

  testWidgets('append-only targets require an unrestricted folder and a directly writable playlist', (tester) async {
    directory.actions.remove('CreateObject');
    directory.emptyFolder = 'Party';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('PC Directory / Private'), findsOneWidget);
    await up(tester);
    expect(folderRow('Private'), findsOneWidget);
    expect(folderRow('Party'), findsNothing);
    expect(folderRow('Music'), findsNothing);
    await tap(tester, 'Private');
    expect(selectedPlaylist(tester), isNull);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNull);
    expect(find.text('Choose an existing playlist in this folder.'), findsOneWidget);
    await choosePlaylist(tester, 'Mix');
    expect(directory.writes, isEmpty);
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
    directory.folderContents['Private'] = _playlistXml('Private/new', title: 'Replacement');
    await tap(tester, 'Open');
    expect(find.textContaining(RegExp(r'Private$')), findsOneWidget);
    expect(selectedPlaylist(tester), isNull);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNull);
    await choosePlaylist(tester, 'Replacement');
    await tap(tester, 'Add');
    expect(directory.writes.last, ('append', 'Private/new', '42'));
  });

  testWidgets('cancelling the new playlist on a phone leaves the server untouched', (tester) async {
    tester.view.physicalSize = const Size(375, 667);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester, 'Party');
    await tap(tester, 'New');
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.enterText(find.byType(TextField), '   ');
    await tester.pump();
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Create and add')).onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'Night');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(directory.writes, isEmpty);
    await tap(tester, 'Cancel');
    expect(directory.writes, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
  });

  for (final refuseAppend in [false, true]) {
    testWidgets('creates in the chosen folder then reports append ${refuseAppend ? 'failure' : 'success'}', (
      tester,
    ) async {
      directory.refuseAppend = refuseAppend;
      await open(tester, 'Party');
      await tap(tester, 'New');
      await tester.enterText(find.byType(TextField), ' Late Night ');
      await tester.pump();
      expect(directory.writes, isEmpty);
      await tap(tester, 'Create and add');
      expect(directory.writes, [('create', 'Party', 'Late Night'), ('append', 'Party/new', '42')]);
      if (refuseAppend) {
        expect(app.lastPlaylistDestination(server), isNull);
        expect(find.textContaining('Created “Late Night”'), findsOneWidget);
        expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
      } else {
        expect(find.text('Added “Track” to “Late Night”'), findsOneWidget);
      }
    });
  }
}
