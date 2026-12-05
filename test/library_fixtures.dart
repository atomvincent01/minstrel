import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/playback/audio_handler.dart';
import 'package:minstrel/playback/output.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

class _Output extends Fake implements Output {
  @override
  String get name => 'This device';
  @override
  bool get isLocal => true;
}

class LibraryTestPlayer extends Fake implements MinstrelAudioHandler {
  @override
  final mediaItem = BehaviorSubject<MediaItem?>.seeded(null);
  @override
  final outputListenable = ValueNotifier<Output>(_Output());
  @override
  Output get output => outputListenable.value;

  Future<void> dispose() async {
    outputListenable.dispose();
    await mediaItem.close();
  }
}

String container(String id, String title, {String cls = 'object.container.album.musicAlbum'}) =>
    '<container id="$id" parentID="p"><dc:title>$title</dc:title><upnp:class>$cls</upnp:class></container>';

String track(String id, String title, {String cls = 'object.item.audioItem.musicTrack', String album = 'Album'}) =>
    '<item id="$id" parentID="p"><dc:title>$title</dc:title><upnp:class>$cls</upnp:class>'
    '<upnp:album>$album</upnp:album><upnp:artist>Walter</upnp:artist>'
    '<upnp:albumArtURI>http://192.168.1.9:9790/art/$id.jpg</upnp:albumArtURI>'
    '<res protocolInfo="http-get:*:audio/flac:*">http://192.168.1.9:9790/$id.flac</res></item>';

List<DidlObject> didl(List<String> parts, {String? serverUdn}) =>
    parseDidlLite(wrapDidlLite(parts.join()), serverUdn: serverUdn);

BrowseResult browsePage(List<DidlObject> objects, int start, int count) =>
    BrowseResult(objects.skip(start).take(count).toList(), objects.length, 1);
