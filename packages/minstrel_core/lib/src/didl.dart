import 'package:xml/xml.dart';

import 'protocol_info.dart';
import 'upnp_time.dart';
import 'xml_util.dart';

/// A person credited on an object, with the DIDL role attribute when present
/// (Composer, Conductor, Performer, AlbumArtist, ...).
class Contributor {
  final String name;
  final String? role;

  const Contributor(this.name, [this.role]);

  @override
  String toString() => role == null ? name : '$name ($role)';
}

/// One `<res>` element: a URL at which the object can be fetched, in one
/// particular format. Servers that transcode list several of these.
class DidlResource {
  final Uri uri;
  final ProtocolInfo? protocolInfo;
  final Duration? duration;
  final int? size;
  final int? bitrate; // bytes per second, per the UPnP spec
  final int? sampleFrequency;
  final int? bitsPerSample;
  final int? channels;

  const DidlResource({
    required this.uri,
    this.protocolInfo,
    this.duration,
    this.size,
    this.bitrate,
    this.sampleFrequency,
    this.bitsPerSample,
    this.channels,
  });

  String? get mimeType => protocolInfo?.mimeType;

  bool get isHttp => uri.isScheme('http') || uri.isScheme('https');

  /// Whether this FLAC resource can be opened at a playback time over HTTP.
  bool get supportsTimeSeek =>
      isHttp && mimeType == 'audio/flac' && protocolInfo?.advertisesTimeSeek == true;

  /// The URL can distinguish UTF-8 M3U8 from M3U even when the MIME type cannot.
  String? get playlistExtension {
    final name = uri.pathSegments.lastOrNull?.toLowerCase() ?? '';
    final ext = name.split('.').last;
    if (name.contains('.') && const {'m3u8', 'm3u', 'pls', 'asx', 'xspf', 'wpl'}.contains(ext)) {
      return ext;
    }
    return switch (mimeType) {
      'application/vnd.apple.mpegurl' || 'application/x-mpegurl' => 'm3u8',
      'audio/mpegurl' || 'audio/x-mpegurl' => 'm3u',
      'audio/x-scpls' || 'application/pls+xml' => 'pls',
      'video/x-ms-asf' || 'video/x-ms-asx' || 'audio/x-ms-asx' => 'asx',
      'application/xspf+xml' => 'xspf',
      'application/vnd.ms-wpl' => 'wpl',
      _ => null,
    };
  }

  DidlResource withUri(Uri uri) => DidlResource(
        uri: uri,
        protocolInfo: protocolInfo,
        duration: duration,
        size: size,
        bitrate: bitrate,
        sampleFrequency: sampleFrequency,
        bitsPerSample: bitsPerSample,
        channels: channels,
      );

  bool get isLossless => const {
        'audio/flac',
        'audio/wav',
        'audio/aiff',
        'audio/l16',
        'audio/dsf',
        'audio/dff',
      }.contains(mimeType);

  /// Short human-readable format, such as `FLAC 24/96`.
  String get formatLabel {
    final mime = mimeType ?? '';
    final name = switch (mime) {
      'audio/flac' => 'FLAC',
      'audio/mpeg' => 'MP3',
      'audio/mp4' => 'AAC',
      'audio/aac' => 'AAC',
      'audio/wav' => 'WAV',
      'audio/aiff' => 'AIFF',
      'audio/l16' => 'PCM',
      'audio/ogg' => 'Ogg',
      'audio/dsf' || 'audio/dff' => 'DSD',
      'audio/wma' => 'WMA',
      _ => mime.contains('/') ? mime.split('/').last.toUpperCase() : '?',
    };
    if (isLossless && sampleFrequency != null) {
      final khz = sampleFrequency! / 1000;
      final rate = khz == khz.roundToDouble()
          ? khz.toStringAsFixed(0)
          : khz.toStringAsFixed(1);
      return bitsPerSample != null ? '$name $bitsPerSample/$rate' : '$name $rate kHz';
    }
    if (!isLossless && bitrate != null) {
      return '$name ${(bitrate! * 8 / 1000).round()}k';
    }
    return name;
  }

  /// Whether this copy is at least as good as [other]: whether one kept on
  /// this device can stand in for the one at home.
  ///
  /// Cautious where the figures are silent — a copy is good enough only when
  /// nothing known about it is worse. Streaming a track we already had costs
  /// a little data; quietly playing a worse copy is the kind of thing nobody
  /// notices and everybody would mind.
  bool atLeast(DidlResource other) {
    if (isLossless != other.isLossless) return isLossless;
    if (isLossless) {
      // Lossless is lossless: only the sample format can separate two
      // copies, and FLAC against WAV of the same master is a wash.
      if (_worse(bitsPerSample, other.bitsPerSample)) return false;
      if (_worse(sampleFrequency, other.sampleFrequency)) return false;
      return true;
    }
    // Lossy: the bitrate is what differs. Without it only an identical
    // format can be taken for the same encode.
    if (bitrate != null && other.bitrate != null) return bitrate! >= other.bitrate!;
    return mimeType == other.mimeType;
  }

  /// Whether this copy is worth replacing [other] with. Equal copies are
  /// not: re-fetching an album to no audible end is pure waste.
  bool isBetterThan(DidlResource other) => atLeast(other) && !other.atLeast(this);

  static bool _worse(int? a, int? b) => a != null && b != null && a < b;

  static DidlResource? fromXml(XmlElement e, {Uri? base}) {
    final text = e.innerText.trim();
    if (text.isEmpty) return null;
    final uri = Uri.tryParse(text);
    if (uri == null) return null;
    return DidlResource(
      uri: base != null ? base.resolveUri(uri) : uri,
      protocolInfo: ProtocolInfo.parse(e.attr('protocolInfo')),
      duration: parseUpnpDuration(e.attr('duration')),
      size: int.tryParse(e.attr('size') ?? ''),
      bitrate: int.tryParse(e.attr('bitrate') ?? ''),
      sampleFrequency: int.tryParse(e.attr('sampleFrequency') ?? ''),
      bitsPerSample: int.tryParse(e.attr('bitsPerSample') ?? ''),
      channels: int.tryParse(e.attr('nrAudioChannels') ?? ''),
    );
  }
}

/// A container or item from a ContentDirectory Browse or Search result.
sealed class DidlObject {
  final String id;
  final String parentId;
  final bool restricted;
  final String title;
  final String upnpClass;
  final List<Contributor> artists;
  final List<Contributor> creators;
  final String? album;
  final String? genre;
  final String? date;
  final Uri? albumArt;
  final List<DidlResource> resources;

  /// The original `<item>` or `<container>` XML, kept so it can be handed to
  /// a renderer as metadata unchanged (renderers display what servers send).
  final String rawXml;

  const DidlObject({
    required this.id,
    required this.parentId,
    this.restricted = true,
    required this.title,
    required this.upnpClass,
    required this.artists,
    required this.creators,
    required this.album,
    required this.genre,
    required this.date,
    required this.albumArt,
    this.resources = const [],
    required this.rawXml,
  });

  bool get isPlaylist;

  /// The downloadable playlist itself, excluding album art and other resources.
  DidlResource? get playlistResource {
    if (!isPlaylist) return null;
    DidlResource? fallback;
    for (final resource in resources) {
      final ext = resource.playlistExtension;
      if (!resource.isHttp || ext == null) continue;
      if (resource.uri.path.toLowerCase().endsWith('.$ext')) return resource;
      fallback ??= resource;
    }
    return fallback;
  }

  /// Contributors with the given role, case-insensitive.
  Iterable<String> withRole(String role) => artists
      .where((a) => a.role?.toLowerCase() == role.toLowerCase())
      .map((a) => a.name);

  /// The main performer line: artists without a role, falling back to
  /// dc:creator. Composers and album artists are reported separately.
  String? get performer {
    final plain = artists.where((a) => a.role == null).map((a) => a.name);
    if (plain.isNotEmpty) return plain.toSet().join(', ');
    final creator = creators.map((c) => c.name);
    return creator.isEmpty ? null : creator.toSet().join(', ');
  }

  String? get composer {
    final c = withRole('Composer').toSet();
    return c.isEmpty ? null : c.join(', ');
  }

  String? get conductor {
    final c = withRole('Conductor').toSet();
    return c.isEmpty ? null : c.join(', ');
  }

  /// Tags in [rawXml] that have no field of their own, such as
  /// upnp:albumArtist, dc:description or a server's own extras, in the
  /// order the server sent them.
  List<({String name, String? role, String value})> get otherTags {
    try {
      final e = XmlDocument.parse(rawXml).rootElement;
      return [
        for (final c in e.childElements)
          if (!_ownFields.contains(c.name.local) && c.innerText.trim().isNotEmpty)
            (name: c.name.local, role: _role(c), value: c.innerText.trim()),
      ];
    } on XmlException {
      return const [];
    }
  }
}

/// Tags parsed into fields of [DidlObject] and [DidlItem], or of no
/// interest to a listener.
const _ownFields = {
  'title', 'artist', 'creator', 'album', 'originalTrackNumber', 'genre', 'date', //
  'res', 'class', 'albumArtURI', 'writeStatus', 'createClass',
};

class DidlContainer extends DidlObject {
  static const playlistClass = 'object.container.playlistContainer';
  static const folderClass = 'object.container.storageFolder';
  final int? childCount;
  final bool searchable;
  final bool canCreatePlaylist;
  final bool canCreateFolder;

  const DidlContainer({
    required super.id,
    required super.parentId,
    required super.title,
    required super.upnpClass,
    required super.artists,
    required super.creators,
    required super.album,
    required super.genre,
    required super.date,
    required super.albumArt,
    required super.rawXml,
    super.resources,
    required this.childCount,
    required this.searchable,
    super.restricted,
    this.canCreatePlaylist = false,
    this.canCreateFolder = false,
  });

  @override
  bool get isPlaylist => _isClassOrDerived(upnpClass, playlistClass);

  /// A reference can be added to this specific server object.
  bool get isWritablePlaylist => !restricted && isPlaylist;
}

bool _isClassOrDerived(String actual, String base) =>
    actual == base || actual.startsWith('$base.');

/// Credits available for an optional second line in track lists.
enum TrackDetailField {
  artist('Artist'),
  album('Album'),
  composer('Composer');

  const TrackDetailField(this.label);
  final String label;

  static const defaults = [artist, album];
}

class DidlItem extends DidlObject {
  final int? trackNumber;

  /// Other sizes or formats offered after the server's preferred artwork.
  final List<Uri> additionalAlbumArt;

  /// The original ContentDirectory item ID for a reference occurrence.
  final String? refId;

  /// The server that supplied this item ID. Renderer metadata alone doesn't identify it.
  final String? serverUdn;

  const DidlItem({
    required super.id,
    required super.parentId,
    super.restricted,
    required super.title,
    required super.upnpClass,
    required super.artists,
    required super.creators,
    required super.album,
    required super.genre,
    required super.date,
    required super.albumArt,
    required super.rawXml,
    required super.resources,
    required this.trackNumber,
    this.additionalAlbumArt = const [],
    this.refId,
    this.serverUdn,
  });

  bool get isAudio => upnpClass.startsWith('object.item.audioItem');

  @override
  bool get isPlaylist => _isClassOrDerived(upnpClass, 'object.item.playlistItem');

  String get artistAndAlbum => trackSubtitle(TrackDetailField.defaults);

  /// Join the selected credits that the server supplied, in display order.
  String trackSubtitle(Iterable<TrackDetailField> fields) => [
        for (final field in fields)
          switch (field) {
            TrackDetailField.artist => performer,
            TrackDetailField.album => album,
            TrackDetailField.composer => composer,
          },
      ].nonNulls.join(' · ');

  /// The other formats the server offers this item in, besides [played]:
  /// a transcoded MP3, say, or, with MinimStreamer told to offer it
  /// (`flac:wav24/-`), the original file behind an upsampled stream.
  /// Which one is the original only the server knows; it doesn't say.
  List<String> otherFormats(DidlResource? played) =>
      ({for (final r in resources) r.formatLabel}..remove(played?.formatLabel)).toList();

  bool get isVideo => upnpClass.startsWith('object.item.videoItem');

  /// Whether Minstrel can play it at all. Separate from [isAudio], which
  /// answers a different question: the queue, the car and the renderers all
  /// deal in audio, while video is played on this device alone.
  bool get isPlayable => isAudio || isVideo;

  Duration? get duration {
    for (final r in resources) {
      if (r.duration != null) return r.duration;
    }
    return null;
  }

  /// DIDL-Lite document describing just this item, for
  /// SetAVTransportURI / SetNextAVTransportURI metadata.
  ///
  /// [resource] replaces the item's own `<res>` elements, for when the URL
  /// the player is given is not the one the server advertised: a track
  /// relayed through this phone, or a queue restored from a snapshot.
  /// Players such as HEOS ones read the `<res>` in the metadata rather than
  /// the URI they were handed, so the two have to agree.
  String toDidlLite({DidlResource? resource, Map<Uri, Uri?> artwork = const {}}) {
    final xml = resource == null ? rawXml : itemXmlWithResource(rawXml, resource);
    if (artwork.isEmpty) return wrapDidlLite(xml);
    final item = XmlDocument.parse(xml).rootElement;
    for (final tag in item.children$('albumArtURI').toList()) {
      final uri = Uri.tryParse(tag.innerText.trim());
      if (!artwork.containsKey(uri)) continue;
      final target = artwork[uri];
      if (target == null) {
        tag.remove();
      } else {
        tag.innerText = target.toString();
      }
    }
    return wrapDidlLite(item.toXmlString());
  }
}

/// Replaces the `<res>` elements of [itemXml] with a single one describing
/// [r], carrying over every attribute [r] has.
///
/// Dropping all but protocolInfo and duration was a mistake worth not
/// repeating: a relayed track is the server's own file byte for byte, only
/// fetched by another route, so its size, bitrate, sample rate, depth and
/// channel count are all still true — and players in the HEOS family
/// decide whether they can decode a stream from exactly those, refusing it
/// outright when they are missing.
String itemXmlWithResource(String itemXml, DidlResource r) {
  final d = r.duration;
  String attr(String name, Object? value) => value == null ? '' : ' $name="$value"';
  final res = '<res protocolInfo="${xmlEscape(r.protocolInfo.toString())}"'
      '${d != null && d > Duration.zero ? ' duration="${formatUpnpResDuration(d)}"' : ''}'
      '${attr('size', r.size)}'
      '${attr('bitrate', r.bitrate)}'
      '${attr('sampleFrequency', r.sampleFrequency)}'
      '${attr('bitsPerSample', r.bitsPerSample)}'
      '${attr('nrAudioChannels', r.channels)}'
      '>${xmlEscape(r.uri.toString())}</res>';
  final stripped = itemXml.replaceAll(RegExp(r'<res\b[^>]*?(/>|>.*?</res>)', dotAll: true), '');
  final end = stripped.lastIndexOf('</item>');
  return end < 0 ? stripped : '${stripped.substring(0, end)}$res${stripped.substring(end)}';
}

const _didlOpen =
    '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
    'xmlns:dc="http://purl.org/dc/elements/1.1/" '
    'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" '
    'xmlns:dlna="urn:schemas-dlna-org:metadata-1-0/">';

String wrapDidlLite(String inner) => '$_didlOpen$inner</DIDL-Lite>';

/// Parses a DIDL-Lite document. Relative URLs are resolved against [base].
/// Malformed objects are skipped rather than failing the whole page.
List<DidlObject> parseDidlLite(String xml, {Uri? base, String? serverUdn}) {
  final doc = XmlDocument.parse(xml);
  final root = doc.rootElement;
  final result = <DidlObject>[];
  for (final e in root.childElements) {
    final kind = e.name.local;
    if (kind != 'item' && kind != 'container') continue;
    // Renderers that store metadata often strip the id from items.
    final id = e.attr('id') ?? (kind == 'item' ? '' : null);
    if (id == null) continue;

    final artists = e
        .children$('artist')
        .map((a) => Contributor(a.innerText.trim(), _role(a)))
        .where((a) => a.name.isNotEmpty)
        .toList();
    final creators = e
        .children$('creator')
        .map((a) => Contributor(a.innerText.trim(), _role(a)))
        .where((a) => a.name.isNotEmpty)
        .toList();
    final artwork = <Uri>[];
    for (final tag in e.children$('albumArtURI')) {
      final text = tag.innerText.trim();
      final uri = text.isEmpty ? null : Uri.tryParse(text);
      if (uri == null) continue;
      final resolved = base?.resolveUri(uri) ?? uri;
      artwork.add(resolved);
      // The renderer and saved queues do not have the Browse response's base.
      if (resolved != uri) tag.innerText = resolved.toString();
    }

    final raw = _serialiseDetached(e, root);
    final resources = e.children$('res').map((r) => DidlResource.fromXml(r, base: base)).nonNulls.toList();

    final common = (
      id: id,
      parentId: e.attr('parentID') ?? '',
      title: e.childText('title') ?? '',
      upnpClass: e.childText('class') ?? '',
      album: e.childText('album'),
      genre: e.childText('genre'),
      date: e.childText('date'),
      albumArt: artwork.firstOrNull,
    );

    // Only the standard DIDL attributes authorize reference edits. Vendors
    // can use the same local names in their own namespaces.
    final restricted = !const {'0', 'false'}.contains(e.getAttribute('restricted'));
    if (kind == 'container') {
      bool canCreate(String type) => !restricted && e.children$('createClass').any((c) {
        final base = c.innerText.trim();
        return type == base || (const {'1', 'true'}.contains(c.attr('includeDerived')) && _isClassOrDerived(type, base));
      });
      result.add(DidlContainer(
        id: common.id,
        parentId: common.parentId,
        title: common.title,
        upnpClass: common.upnpClass,
        artists: artists,
        creators: creators,
        album: common.album,
        genre: common.genre,
        date: common.date,
        albumArt: common.albumArt,
        rawXml: raw,
        resources: resources,
        childCount: int.tryParse(e.attr('childCount') ?? ''),
        searchable: e.attr('searchable') == '1' || e.attr('searchable') == 'true',
        restricted: restricted,
        canCreatePlaylist: canCreate(DidlContainer.playlistClass),
        canCreateFolder: canCreate(DidlContainer.folderClass),
      ));
    } else {
      result.add(DidlItem(
        additionalAlbumArt: artwork.length > 1 ? artwork.sublist(1) : const [],
        serverUdn: serverUdn,
        restricted: restricted,
        refId: e.getAttribute('refID'),
        id: common.id,
        parentId: common.parentId,
        title: common.title,
        upnpClass: common.upnpClass,
        artists: artists,
        creators: creators,
        album: common.album,
        genre: common.genre,
        date: common.date,
        albumArt: common.albumArt,
        rawXml: raw,
        resources: resources,
        trackNumber: int.tryParse(e.childText('originalTrackNumber') ?? ''),
      ));
    }
  }
  return result;
}

String? _role(XmlElement e) {
  final r = e.attr('role')?.trim();
  return (r == null || r.isEmpty) ? null : r;
}

/// Serialises [e] so it stands alone: namespace declarations it inherited
/// from the DIDL-Lite root (including vendor ones) are copied onto it.
String _serialiseDetached(XmlElement e, XmlElement root) {
  final copy = e.copy();
  final declared = copy.attributes.map((a) => a.name.qualified).toSet();
  for (final a in root.attributes) {
    final isNs = a.name.prefix == 'xmlns' || a.name.qualified == 'xmlns';
    if (isNs && !declared.contains(a.name.qualified)) {
      copy.attributes.add(a.copy());
    }
  }
  return copy.toXmlString();
}
