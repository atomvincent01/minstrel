import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/car/car_library.dart';
import 'package:minstrel/car/carplay.dart';
import 'package:minstrel/playback/audio_handler.dart';
import 'package:minstrel/playback/local_output.dart';
import 'package:minstrel/playback/output.dart';
import 'package:minstrel/playback/renderer_recovery.dart';
import 'package:minstrel/widgets/cover_art.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

void expectTrackArtwork(WidgetTester tester, Finder row, double side) {
  final tile = tester.getRect(row);
  final cover = tester.getRect(find.descendant(of: row, matching: find.byType(CoverArt)));
  expect(cover.width, side);
  expect(cover.height, side);
  expect(cover.top - tile.top, greaterThanOrEqualTo(4));
  expect(tile.bottom - cover.bottom, greaterThanOrEqualTo(4));
}

CarServer carServer({String udn = 'uuid:minim', String name = 'MinimServer', String? via = 'Home', Uri? icon}) =>
    (udn: udn, name: name, via: via, icon: icon, placeholder: Icons.dns);

/// Exercise the same channel and codec as the CarPlay scene.
Future<Future<Object?> Function(String, Map<String, Object>)> carPlayRequests(CarLibrary menus, CarTestPlayer player) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final modes = ValueNotifier(false);
  addTearDown(modes.dispose);
  const channel = MethodChannel('org.minstrelplayer/carplay');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (_) async => null);
  addTearDown(() {
    channel.setMethodCallHandler(null);
    messenger.setMockMethodCallHandler(channel, null);
  });
  await CarPlayBridge(menus, player, modes).start();

  Future<Object?> invoke(String method, Map<String, Object> args) async {
    final call = MethodCall(method, args);
    final result = await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(call), null);
    return channel.codec.decodeEnvelope(result!);
  }

  return invoke;
}

class _Output extends Fake implements LocalOutput {
  @override
  final playingFromCache = ValueNotifier<bool?>(null);
  @override
  final preloadHome = ValueNotifier<String?>(null);
  @override
  String get id => 'local';
  @override
  String get name => 'This device';
  @override
  bool get isLocal => true;
}

class LibraryTestRecovery extends Fake implements RendererRecovery {
  @override
  final waiting = ValueNotifier<String?>(null);
  @override
  final notice = ValueNotifier<String?>(null);

  int disconnects = 0;
  @override
  Future<void> disconnect() async {
    disconnects++;
    notice.value = null;
  }
}

class LibraryTestPlayer extends Fake implements MinstrelAudioHandler {
  @override
  bool lastPlayedOnRenderer = false;
  @override
  final mediaItem = BehaviorSubject<MediaItem?>.seeded(null);
  @override
  final positions = BehaviorSubject<Duration>.seeded(Duration.zero);
  @override
  final playbackState = BehaviorSubject<PlaybackState>.seeded(PlaybackState());
  @override
  final queue = BehaviorSubject<List<MediaItem>>.seeded([]);
  @override
  List<QueueEntry> entries = const [];

  void loadTracks(Iterable<DidlItem> items) {
    entries = [for (final item in items) QueueEntry(item, item.resources.first)];
    queue.add([
      for (final e in entries)
        MediaItem(id: e.resource.uri.toString(), title: e.item.title, artist: e.item.performer, artUri: e.item.albumArt),
    ]);
  }

  void report(int index, {bool playing = true, AudioProcessingState state = AudioProcessingState.ready}) {
    playbackState.add(PlaybackState(queueIndex: index, playing: playing, processingState: state));
  }
  @override
  final LocalOutput localOutput = _Output();
  @override
  late final outputListenable = ValueNotifier<Output>(localOutput);
  @override
  Output get output => outputListenable.value;

  Future<void> dispose() async {
    outputListenable.dispose();
    localOutput.playingFromCache.dispose();
    localOutput.preloadHome.dispose();
    await positions.close();
    await mediaItem.close();
    await playbackState.close();
    await queue.close();
  }
}

class CarTestPlayer extends LibraryTestPlayer {
  List<String> get played => [for (final entry in entries) entry.item.title];
  int? get start => playbackState.value.queueIndex;
  bool resumed = false;

  @override
  Future<void> playItems(List<DidlItem> items, int start) async {
    loadTracks(items);
    report(start);
  }

  @override
  Future<void> play() async => resumed = true;
}

class MemoryHistory implements CarHistoryStore {
  List<String> entries = [];
  @override
  List<String> load() => entries;
  @override
  Future<void> save(List<String> e) async => entries = e;
}

String container(String id, String title, {String cls = 'object.container.album.musicAlbum', String tags = ''}) =>
    '<container id="$id" parentID="p"><dc:title>$title</dc:title><upnp:class>$cls</upnp:class>$tags</container>';

String track(String id, String title, {String cls = 'object.item.audioItem.musicTrack', String album = 'Album',
    Uri? artwork, Duration? duration}) =>
    '<item id="$id" parentID="p"><dc:title>$title</dc:title><upnp:class>$cls</upnp:class>'
    '<upnp:album>$album</upnp:album><upnp:artist>Walter</upnp:artist>'
    '<upnp:albumArtURI>${artwork ?? 'http://192.168.1.9:9790/art/$id.jpg'}</upnp:albumArtURI>'
    '<res protocolInfo="http-get:*:audio/flac:*"${duration == null ? '' : ' duration="${formatUpnpResDuration(duration)}"'}>'
    'http://192.168.1.9:9790/$id.flac</res></item>';

List<DidlObject> didl(List<String> parts, {String? serverUdn}) =>
    parseDidlLite(wrapDidlLite(parts.join()), serverUdn: serverUdn);

BrowseResult browsePage(List<DidlObject> objects, int start, int count) =>
    BrowseResult(objects.skip(start).take(count).toList(), objects.length, 1);
