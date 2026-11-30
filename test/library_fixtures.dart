import 'package:minstrel_core/minstrel_core.dart';

String container(String id, String title, {String cls = 'object.container.album.musicAlbum'}) =>
    '<container id="$id" parentID="p"><dc:title>$title</dc:title><upnp:class>$cls</upnp:class></container>';

String track(String id, String title, {String cls = 'object.item.audioItem.musicTrack', String album = 'Album'}) =>
    '<item id="$id" parentID="p"><dc:title>$title</dc:title><upnp:class>$cls</upnp:class>'
    '<upnp:album>$album</upnp:album><upnp:artist>Walter</upnp:artist>'
    '<upnp:albumArtURI>http://192.168.1.9:9790/art/$id.jpg</upnp:albumArtURI>'
    '<res protocolInfo="http-get:*:audio/flac:*">http://192.168.1.9:9790/$id.flac</res></item>';

List<DidlObject> didl(List<String> parts) => parseDidlLite(wrapDidlLite(parts.join()));

BrowseResult browsePage(List<DidlObject> objects, int start, int count) =>
    BrowseResult(objects.skip(start).take(count).toList(), objects.length, 1);
