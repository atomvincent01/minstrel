import 'package:minstrel_core/minstrel_core.dart';

import '../cache/cache_store.dart';

/// A few public-domain tracks to try Minstrel with when it has nothing
/// else: no server on the network, no paired home, none added by address.
///
/// Nothing is bundled. On request the tracks are fetched from the Internet
/// Archive into the cache, where they are ordinary cached music: listed
/// under "On this device", offered in the car, played with no server. The
/// covers are loaded from the app's repository like any server's art.
/// Sources and licences are in `demo/README.md`.
///
/// A store reviewer is the reason this exists: with no server in reach, the
/// app otherwise has nothing to show. So it is offered only then, and goes
/// away again once there is a server or home of one's own.
abstract final class DemoMusic {
  static const _art = 'https://raw.githubusercontent.com/imush/minstrel/main/demo';
  static const _goldberg = 'https://archive.org/download/The_Open_Goldberg_Variations-11823';
  static const _chopin = 'https://archive.org/download/musopen-chopin';

  static final List<DidlItem> tracks = parseDidlLite(wrapDidlLite([
    _track('goldberg-1', 'Variatio 1 a 1 Clav.', 'Kimiko Ishizaka', 'Bach: Goldberg Variations', 1,
        '$_art/goldberg.jpg', '$_goldberg/Kimiko_Ishizaka_-_02_-_Variatio_1_a_1_Clav.mp3', 115510, 3329885),
    _track('goldberg-2', 'Variatio 2 a 1 Clav.', 'Kimiko Ishizaka', 'Bach: Goldberg Variations', 2,
        '$_art/goldberg.jpg', '$_goldberg/Kimiko_Ishizaka_-_03_-_Variatio_2_a_1_Clav.mp3', 123790, 3258919),
    _track('chopin-1', 'Prelude No. 1 in C major', 'Musopen', 'Chopin: Preludes, Op. 28', 1,
        '$_art/chopin.jpg', '$_chopin/Prelude%20Op.%2028%20no.%201.mp3', 39860, 800976),
    _track('chopin-3', 'Prelude No. 3 in G major', 'Musopen', 'Chopin: Preludes, Op. 28', 3,
        '$_art/chopin.jpg', '$_chopin/Prelude%20Op.%2028%20no.3.mp3', 57820, 1161720),
    _track('chopin-6', 'Prelude No. 6 in B minor', 'Musopen', 'Chopin: Preludes, Op. 28', 6,
        '$_art/chopin.jpg', '$_chopin/Prelude%20Op.%2028%20no.%206.mp3', 108220, 2053944),
    _track('chopin-10', 'Prelude No. 10 in C-sharp minor', 'Musopen', 'Chopin: Preludes, Op. 28', 10,
        '$_art/chopin.jpg', '$_chopin/Prelude%20Op.%2028%20no.%2010.mp3', 32500, 645144),
    _track('chopin-23', 'Prelude No. 23 in F major', 'Musopen', 'Chopin: Preludes, Op. 28', 23,
        '$_art/chopin.jpg', '$_chopin/Prelude%20Op.%2028%20no.%2023.mp3', 60650, 1214616),
  ].join()))
      .whereType<DidlItem>()
      .toList();

  /// The cache keys of the demo's tracks.
  static final Set<String> keys = {
    for (final t in tracks) CacheStore.keyFor(t.resources.first.uri)!,
  };

  /// What downloading all of it costs, in bytes.
  static int get bytes => tracks.fold(0, (n, t) => n + (t.resources.first.size ?? 0));

  static bool isDemo(String key) => keys.contains(key);

  /// How many of the tracks [cache] holds.
  static int heldIn(CacheStore cache) => keys.where((k) => cache.entry(k) != null).length;

  /// Removes the demo from [cache]; nothing else is touched.
  static Future<void> removeFrom(CacheStore cache) async {
    for (final k in keys) {
      if (cache.entry(k) != null) await cache.remove(k);
    }
  }

  static String _track(String id, String title, String artist, String album, int number, String art, String url,
          int durationMs, int size) =>
      '<item id="demo-$id" parentID="demo" restricted="1">'
      '<dc:title>${_esc(title)}</dc:title>'
      '<dc:creator>${_esc(artist)}</dc:creator>'
      '<upnp:artist>${_esc(artist)}</upnp:artist>'
      '<upnp:album>${_esc(album)}</upnp:album>'
      '<upnp:originalTrackNumber>$number</upnp:originalTrackNumber>'
      '<upnp:albumArtURI>${_esc(art)}</upnp:albumArtURI>'
      '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
      '<res protocolInfo="http-get:*:audio/mpeg:*" '
      'duration="${formatUpnpResDuration(Duration(milliseconds: durationMs))}" size="$size">'
      '${_esc(url)}</res>'
      '</item>';
}

String _esc(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');
