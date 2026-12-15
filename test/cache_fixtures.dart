import 'package:minstrel_core/minstrel_core.dart';

Uri homeUrl(String path) => Uri.parse('http://127.0.0.1:47380/h/home1/u/192.168.1.9:9790/$path');

DidlResource res(String path, {String mime = 'audio/flac', int? bitsPerSample}) =>
    DidlResource(
      uri: homeUrl(path),
      protocolInfo: ProtocolInfo.parse('http-get:*:$mime:*'),
      bitsPerSample: bitsPerSample,
      sampleFrequency: 44100,
    );

DidlItem item(DidlResource r, {String? udn, String? ref}) => parseDidlLite('<DIDL-Lite '
        'xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/" '
        'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
        '<item id="1" parentID="0" restricted="1"${ref == null ? '' : ' refID="$ref"'}><dc:title>A Track</dc:title>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
        '<res protocolInfo="http-get:*:${r.mimeType}:*"'
        '${r.size == null ? '' : ' size="${r.size}"'}>${r.uri}</res>'
        '</item></DIDL-Lite>', serverUdn: udn)
    .whereType<DidlItem>()
    .single;

// Serve a home URL on the test audio socket without pairing a second server.
class CacheTestRoute extends HomeProxy {
  @override
  final int port;
  HomeStatus route = const HomeStatus(HomeState.connected, viaSatellite: true);

  final SatelliteDownload? handoff;
  CacheTestRoute(this.port, {this.handoff});

  @override
  SatelliteDownload? satelliteDownload(Uri uri) => handoff;

  @override
  HomeStatus status(String id) => route;
}
