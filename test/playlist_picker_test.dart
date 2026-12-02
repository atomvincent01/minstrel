import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/widgets/playlist_picker.dart';
import 'package:minstrel/widgets/track_info.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _playlistXml(String id, {bool restricted = false}) =>
    '<container id="$id" restricted="${restricted ? 1 : 0}"><dc:title>Mix</dc:title>'
    '<upnp:class>${DidlContainer.playlistClass}</upnp:class></container>';

class _Directory extends ContentDirectory {
  final writes = <(String, String, String)>[];
  final browseRequests = <(String, int)>[];
  final actions = {'CreateObject', 'CreateReference'};
  int probes = 0;
  bool refuseAppend = false;
  bool prependReferences = false;
  bool shortPages = false;
  final entries = ['101', '102', '103', '104'];
  final sources = {'101': '42', '102': '17', '103': '42', '104': '29'};
  String? restrictedEntry;
  void Function()? afterRemoval;
  Object? writeError;
  Completer<void>? reading;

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

  @override
  Future<DidlObject?> metadata(String id) async {
    final playlist = id.endsWith('/mix');
    if (!playlist && !entries.contains(id)) return null;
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

  @override
  Future<BrowseResult> browse(String id, {int start = 0, int count = 200, String filter = '*', String sort = ''}) async {
    browseRequests.add((id, start));
    if (reading != null) await reading!.future;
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
            : id.endsWith('/mix')
              ? entries.map((entry) => _entryXml(id, entry)).join()
              : _playlistXml('$id/mix'),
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
    final id = 'reference-${writes.length}';
    entries.insert(prependReferences ? 0 : entries.length, id);
    sources[id] = trackId;
    return id;
  }

  @override
  Future<void> reorderPlaylist(String playlistId, List<String> expectedOrder, List<String> newOrder) async {
    writes.add((playlistId, expectedOrder.join(','), newOrder.join(',')));
    if (writeError case final error?) throw error;
    entries.replaceRange(0, entries.length, newOrder);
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
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    app = _Services(await SharedPreferences.getInstance(), registry);
    AppServices.instance = app;
  });
  setUp(() async {
    await app.serverPlaylists.setEnabled(false);
    directory = _Directory();
    server = MediaServer(
      UpnpDevice.parseAll(
        '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
        '<UDN>uuid:test</UDN><friendlyName>Server</friendlyName></device></root>',
        Uri.parse('http://server/'),
      ).single,
      directory,
    );
    registry.source = server;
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

  Future<void> editMenu(WidgetTester tester, {bool optIn = true, MediaServer? target,
      bool restricted = false, VoidCallback? onDeleted}) async {
    await app.serverPlaylists.setEnabled(optIn);
    final playlist = parseDidlLite(wrapDidlLite(_playlistXml('Private/mix', restricted: restricted))).single
        as DidlContainer;
    await launch(tester, (context) {
      final action = editServerPlaylistAction(context, target ?? server, playlist, onDeleted ?? () {});
      showDialog<void>(context: context, builder: (_) => SimpleDialog(children: [?action]));
    });
  }

  Future<void> edit(WidgetTester tester, {VoidCallback? onDeleted}) async {
    await editMenu(tester, onDeleted: onDeleted);
    await tap(tester, 'Edit server playlist');
  }

  Future<void> move(WidgetTester tester, String id, String pastId) async {
    final start = tester.getCenter(find.byKey(ValueKey('drag-$id')));
    final target = tester.getCenter(find.byKey(ValueKey('drag-$pastId')));
    final direction = (target.dy - start.dy).sign;
    final gesture = await tester.startGesture(start);
    await gesture.moveBy(Offset(0, 24 * direction));
    await tester.pump();
    await gesture.moveTo(target + Offset(0, 24 * direction));
    await tester.pump(const Duration(milliseconds: 300));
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

  testWidgets('multiple moves preserve individual occurrences and prefer native reorder', (tester) async {
    directory.actions.addAll([ContentDirectory.reorderPlaylistAction, ContentDirectory.deletePlaylistAction]);
    directory.shortPages = true;
    await edit(tester);
    expect(find.text('Same recording'), findsNWidgets(2));
    expect(find.text('Recording 17'), findsOneWidget);
    expect(find.text('Recording 29'), findsOneWidget);
    expect(find.byTooltip('Delete playlist'), findsOneWidget);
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

  testWidgets('standard reorder keeps duplicates and deletes only the replaced occurrences', (tester) async {
    directory.actions.add(ContentDirectory.deletePlaylistAction);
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
    directory.actions.addAll([ContentDirectory.reorderPlaylistAction, ContentDirectory.deletePlaylistAction]);
    var removed = false;
    await edit(tester, onDeleted: () => removed = true);
    await move(tester, '101', '103');
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNotNull);
    await tester.tap(find.byTooltip('Delete playlist'));
    await tester.pumpAndSettle();
    expect(find.textContaining('“Mix”'), findsOneWidget);
    await tap(tester, 'Cancel');
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    expect(directory.writes, isEmpty);
    expect(removed, isFalse);
  });

  testWidgets('deletion alone is available for an empty playlist and requires confirmation', (tester) async {
    directory.actions.remove('CreateReference');
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    directory.entries.clear();
    var removed = false;
    await edit(tester, onDeleted: () => removed = true);
    expect(find.text('Empty playlist'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    await tester.tap(find.byTooltip('Delete playlist'));
    await tester.pumpAndSettle();
    expect(directory.writes, isEmpty);
    await tap(tester, 'Delete');
    expect(directory.writes, [('delete', 'Private/mix', '')]);
    expect(removed, isTrue);
  });

  for (final conflict in [true, false]) {
    testWidgets('a ${conflict ? "conflict" : "lost reply"} requires a fresh read before another write', (tester) async {
      directory.actions.add(ContentDirectory.reorderPlaylistAction);
      directory.writeError = conflict
          ? UpnpActionException(ContentDirectory.reorderPlaylistAction, code: 800)
          : Exception('Lost reply');
      await edit(tester);
      expect(find.byTooltip('Delete playlist'), findsNothing);
      await move(tester, '101', '103');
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
    await tester.tap(find.text('Edit server playlist'));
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
    expect(find.text('The server cannot reorder this playlist format.'), findsOneWidget);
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

  for (final blocked in ['off', 'restricted', 'home', 'public', 'unsupported']) {
    testWidgets('playlist editor stays hidden for $blocked', (tester) async {
      if (blocked == 'public') directory = _Directory(host: 'player.example.org');
      if (blocked != 'unsupported') directory.actions.add(ContentDirectory.deletePlaylistAction);
      final target = MediaServer(server.device, directory, homeId: blocked == 'home' ? 'remote' : null);
      await editMenu(tester, target: target, optIn: blocked != 'off', restricted: blocked == 'restricted');
      expect(find.text('Edit server playlist'), findsNothing);
      expect(directory.probes, blocked == 'unsupported' ? 1 : 0);
    });
  }

  testWidgets('track info offers server playlists only after opt-in and advertised support', (tester) async {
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
