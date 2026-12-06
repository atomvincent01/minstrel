import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/pages/browse_page.dart';
import 'package:minstrel/playback/audio_handler.dart';
import 'package:minstrel/playback/output.dart';
import 'package:minstrel/widgets/cover_art.dart';
import 'package:minstrel/widgets/playing_track.dart';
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
  final playbackState = BehaviorSubject<PlaybackState>.seeded(PlaybackState());
  @override
  final queue = BehaviorSubject<List<MediaItem>>.seeded([]);
  @override
  List<QueueEntry> entries = const [];

  void loadTracks(Iterable<DidlItem> items) {
    entries = [for (final item in items) QueueEntry(item, item.resources.first)];
    queue.add([for (final e in entries) MediaItem(id: e.resource.uri.toString(), title: e.item.title)]);
  }

  void report(int index, {bool playing = true, AudioProcessingState state = AudioProcessingState.ready}) {
    playbackState.add(PlaybackState(queueIndex: index, playing: playing, processingState: state));
  }

  @override
  final outputListenable = ValueNotifier<Output>(_Output());
  @override
  Output get output => outputListenable.value;
}

class _Services extends Fake with AppPreferences implements AppServices {
  @override
  final _Player player = _Player();
  @override
  final SharedPreferences prefs;

  _Services(this.prefs);
}

void main() {
  late _Services services;
  late _Directory directory;

  final indicator = find.byType(PlayingBars);
  Finder activeRow() => find.ancestor(of: indicator, matching: find.byType(ItemTile));

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    services = _Services(await SharedPreferences.getInstance());
    AppServices.instance = services;
    addTearDown(services.player.mediaItem.close);
    addTearDown(services.player.playbackState.close);
    addTearDown(services.player.queue.close);
    addTearDown(services.player.outputListenable.dispose);
  });

  tearDown(() async {
    services.player.report(0, playing: false);
    services.player.loadTracks(const []);
    await services.trackArtwork.setEnabled(false);
  });

  Future<void> openAlbum(WidgetTester tester, {String? secondTrack}) async {
    final device = UpnpDevice.parseAll(
        '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
        '<UDN>uuid:server</UDN><friendlyName>Library</friendlyName></device></root>',
        Uri.parse('http://server/description.xml')).single;
    directory = _Directory();
    if (secondTrack != null) directory.tracks[1] = didl([secondTrack]).single;
    final server = MediaServer(device, directory);
    await tester.pumpWidget(MaterialApp(home: BrowsePage(server: server, containerId: '0', title: server.name)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('The album'));
    await tester.pumpAndSettle();
  }

  testWidgets('the playing row follows the active queue, including a replacement at the same index', (tester) async {
    await openAlbum(tester);
    final player = services.player;
    await services.trackArtwork.setEnabled(true);
    final tracks = directory.tracks.whereType<DidlItem>().take(2);
    player.loadTracks(tracks);
    player.report(0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(indicator, findsOneWidget);
    expect(tester.widget<ItemTile>(activeRow()).item.title, 'First');
    expect(tester.getRect(indicator), tester.getRect(find.descendant(of: activeRow(), matching: find.byType(CoverArt))));
    expect(find.bySemanticsLabel(RegExp('Now playing')), findsWidgets);
    player.report(1);
    await tester.pump();
    expect(tester.widget<ItemTile>(activeRow()).item.title, 'Second');
    player.loadTracks(tracks.toList().reversed);
    await tester.pump();
    expect(tester.widget<ItemTile>(activeRow()).item.title, 'First');
    await services.trackArtwork.setEnabled(false);
    await tester.pump();
    expect(indicator, findsOneWidget);
    expect(find.descendant(of: activeRow(), matching: find.byType(CoverArt)), findsNothing);
    player.report(1, playing: false);
    await tester.pumpAndSettle();
    expect(indicator, findsNothing);
    for (final state in [AudioProcessingState.buffering, AudioProcessingState.completed, AudioProcessingState.error]) {
      player.report(1, state: state);
      await tester.pump();
      expect(indicator, findsNothing);
    }
  });

  testWidgets('a fresh listing distinguishes repeated tracks and ignores other servers', (tester) async {
    tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final repeated = track('two', 'First').replaceFirst('/two.flac', '/one.flac');
    await openAlbum(tester, secondTrack: repeated);
    final player = services.player;
    player.loadTracks(didl([repeated]).cast<DidlItem>());
    player.report(0);
    await tester.pumpAndSettle();
    expect(indicator, findsOneWidget);
    expect(find.descendant(of: indicator, matching: find.byIcon(Icons.play_arrow_rounded)), findsOneWidget);
    expect(tester.widget<ItemTile>(activeRow()).item.id, 'two');
    final other = repeated.replaceFirst('192.168.1.9:9790/one.flac', 'other:9790/one.flac');
    player.loadTracks(didl([other]).cast<DidlItem>());
    await tester.pumpAndSettle();
    expect(indicator, findsNothing);
  });

  testWidgets('opt-in artwork follows each track on a plain server folder with no subfolders', (tester) async {
    await openAlbum(tester);

    Finder row(String title) => find.widgetWithText(ItemTile, title);
    Finder artwork(String title) => find.descendant(of: row(title), matching: find.byType(CoverArt));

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
