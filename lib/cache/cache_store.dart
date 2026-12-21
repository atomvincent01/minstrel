import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'device_storage.dart';
import 'partial_track.dart';

const int gigabyte = 1024 * 1024 * 1024;

/// One track kept on this device.
class CacheEntry {
  /// What identifies the track at home: see [CacheStore.keyFor].
  final String key;

  /// File name inside the cache directory. Not derived from [key]: a key is
  /// a path of any depth, and file names are not.
  final String file;

  final int bytes;

  /// The copy held here, as a `<res>`. [DidlResource.uri] is the home URL it
  /// came from, which is both its identity and where to fetch it again; the
  /// bytes are in [file].
  final DidlResource resource;

  /// The item's own metadata, kept so the cache can be listed and shown with
  /// no home in reach.
  final String didl;

  /// Pinned entries are never evicted. They still count against the budget:
  /// a budget that pins could exceed would mean nothing.
  final bool pinned;

  final DateTime lastPlayed;
  final String? artworkKey;

  const CacheEntry({
    required this.key,
    required this.file,
    required this.bytes,
    required this.resource,
    required this.didl,
    required this.lastPlayed,
    this.artworkKey,
    this.pinned = false,
  });

  CacheEntry copyWith({bool? pinned, DateTime? lastPlayed}) => CacheEntry(
        key: key,
        file: file,
        bytes: bytes,
        resource: resource,
        didl: didl,
        pinned: pinned ?? this.pinned,
        lastPlayed: lastPlayed ?? this.lastPlayed,
        artworkKey: artworkKey,
      );

  // Existing indexes have only DIDL. Derive the link once on migration.
  static String? _coverKey(String didl) {
    if (!didl.contains('albumArtURI')) return null;
    try {
      final uri = parseDidlLite(didl).whereType<DidlItem>().firstOrNull?.albumArt;
      return uri == null ? null : CacheStore.artworkKeyFor(uri);
    } on Exception {
      return null; // Old, unreadable metadata must not invalidate the music index.
    }
  }

  /// The item as it should be played from here, pointing at the local file.
  DidlItem get item {
    final parsed = parseDidlLite(didl).whereType<DidlItem>().firstOrNull;
    return parsed ?? (throw StateError('cached metadata for $key is not an item'));
  }

  Map<String, Object?> toJson() => {
        'key': key,
        'file': file,
        'bytes': bytes,
        'res': resourceToJson(resource),
        'didl': didl,
        if (pinned) 'pinned': true,
        'lastPlayed': lastPlayed.toIso8601String(),
        if (artworkKey != null) 'artworkKey': artworkKey,
      };

  static CacheEntry? fromJson(Map<String, Object?> j) {
    final key = j['key'] as String?;
    final file = j['file'] as String?;
    final didl = j['didl'] as String?;
    final res = resourceFromJson(j['res']);
    if (key == null || file == null || didl == null || res == null) return null;
    return CacheEntry(
      key: key,
      file: file,
      bytes: (j['bytes'] as num?)?.toInt() ?? 0,
      resource: res,
      didl: didl,
      pinned: j['pinned'] == true,
      artworkKey: j['artworkKey'] as String? ?? _coverKey(didl),
      lastPlayed: DateTime.tryParse(j['lastPlayed'] as String? ?? '') ?? DateTime.now(),
    );
  }
}

/// A `<res>` as JSON, shared by the cache index and the fetcher's queue.
Map<String, Object?> resourceToJson(DidlResource r) {
  final p = r.protocolInfo;
  return {
    'uri': r.uri.toString(),
    if (p != null) 'protocolInfo': '${p.protocol}:${p.network}:${p.contentFormat}:${p.additionalInfo}',
    if (r.duration != null) 'durationMs': r.duration!.inMilliseconds,
    if (r.size != null) 'size': r.size,
    if (r.bitrate != null) 'bitrate': r.bitrate,
    if (r.sampleFrequency != null) 'sampleFrequency': r.sampleFrequency,
    if (r.bitsPerSample != null) 'bitsPerSample': r.bitsPerSample,
    if (r.channels != null) 'channels': r.channels,
  };
}

DidlResource? resourceFromJson(Object? raw) {
  if (raw is! Map) return null;
  final j = raw.cast<String, Object?>();
  final uri = Uri.tryParse(j['uri'] as String? ?? '');
  if (uri == null) return null;
  final ms = (j['durationMs'] as num?)?.toInt();
  return DidlResource(
    uri: uri,
    protocolInfo: ProtocolInfo.parse(j['protocolInfo'] as String?),
    duration: ms == null ? null : Duration(milliseconds: ms),
    size: (j['size'] as num?)?.toInt(),
    bitrate: (j['bitrate'] as num?)?.toInt(),
    sampleFrequency: (j['sampleFrequency'] as num?)?.toInt(),
    bitsPerSample: (j['bitsPerSample'] as num?)?.toInt(),
    channels: (j['channels'] as num?)?.toInt(),
  );
}

/// One source's validators. Several sources can name the same image file.
class _Artwork {
  final String file;
  final int bytes;
  final String? tag;
  final String? modified;
  final String? digest;
  final int lifetime;
  DateTime checked;
  DateTime used;

  _Artwork(this.file, this.bytes, this.checked, this.used, this.lifetime, this.tag, this.modified, this.digest);

  String pathIn(Directory dir) => '${dir.path}/$file';

  Map<String, Object?> toJson() => {
        'file': file, 'bytes': bytes, 'checked': checked.millisecondsSinceEpoch,
        'used': used.millisecondsSinceEpoch, 'lifetime': lifetime,
        if (tag != null) 'tag': tag,
        if (modified != null) 'modified': modified,
        if (digest != null) 'digest': digest,
      };

  static _Artwork? fromJson(Object? row) {
    if (row case {'file': String file, 'bytes': int size, 'checked': int checked,
        'used': int used, 'lifetime': int lifetime}) {
      if (!RegExp(r'^[a-f0-9]{64}\.art$').hasMatch(file) || size <= 0) return null;
      return _Artwork(file, size, DateTime.fromMillisecondsSinceEpoch(checked),
          DateTime.fromMillisecondsSinceEpoch(used), lifetime,
          row['tag'] as String?, row['modified'] as String?, row['digest'] as String?);
    }
    return null;
  }
}

typedef CachedArtwork = ({Uint8List bytes, String? tag, String? modified, String? digest, int lifetime, int age});

/// Music kept on this device so it plays away from home, or when home can't
/// be reached.
///
/// A least-recently-played cache under a budget the owner sets, filled by
/// [CacheFetcher]. Local playback can use a growing prefix. A renderer
/// at home still fetches independently of the phone.
///
/// Two limits, which are not the same thing. The **budget** is the owner's,
/// and eviction serves it. The **device** being nearly full is a separate
/// brake that only ever stops new entries: a cache that deleted other
/// people's files to make room for itself would be worse than one that
/// stops and says so.
class CacheStore extends ChangeNotifier {
  /// Where the files live. In Application Support rather than a caches
  /// directory, which both platforms may empty under pressure — that would
  /// quietly throw away music somebody pinned on purpose.
  final Directory dir;

  /// Seam for tests, which have no device to measure.
  @visibleForTesting
  final Future<StorageSpace?> Function() space;

  /// How full the device has to be before nothing more is kept.
  static const brake = 0.95;

  /// Names in [dir] that are bookkeeping rather than cached music, and so
  /// are not swept away as strays.
  static const reserved = {'index.json', 'artwork-index.json', 'wanted.json'};

  CacheStore(this.dir, {Future<StorageSpace?> Function()? space})
      : space = space ?? DeviceStorage.space;

  final Map<String, CacheEntry> _entries = {};
  final Map<String, PartialTrack> _partials = {};
  final Map<String, _Artwork> _artwork = {};
  // The persisted file name is the SHA-256 of the bytes, shared by every
  // matching track and album URL. Rebuild the reverse index once on load.
  final _artworkRefs = <String, int>{};
  bool get hasArtworkDigests => _artwork.values.any((art) => art.digest != null);
  int _nextFile = 1;

  /// Whether to keep music and its covers.
  ///
  /// Turning it off empties the cache, which is why the switch asks first:
  /// a feature that says off while holding several gigabytes would be
  /// lying, and freeing the space is usually the reason for turning it off.
  bool enabled = true;

  /// Protect a local file between range requests, including while paused.
  String? Function()? playingKey;

  /// What the cache may hold, in bytes. Zero means nothing can be kept.
  int budget = 0;

  /// The budget to start with: a tenth of the free space, in whole
  /// gigabytes.
  ///
  /// Rounded down, so the default never overcommits a phone that is nearly
  /// full. Below a gigabyte it rounds to nothing, and a cache too small for
  /// an album is only good for producing warnings, so a gigabyte is the
  /// floor and less free space than that starts the feature off.
  static int defaultBudget(StorageSpace? space) {
    if (space == null) return gigabyte;
    if (space.free < gigabyte) return 0;
    final tenth = (space.free ~/ 10) ~/ gigabyte * gigabyte;
    return tenth < gigabyte ? gigabyte : tenth;
  }

  List<CacheEntry> get entries => _entries.values.toList()
    ..sort((a, b) => b.lastPlayed.compareTo(a.lastPlayed));

  /// Browsing remains useful over a satellite even when music storage is off.
  int get storageLimit => enabled ? budget : 128 * 1024 * 1024;

  /// A home URL changes port on restart. Unlike a track key, a cover's
  /// validator belongs to one source, including its home, scheme and query.
  static String? artworkKeyFor(Uri uri) {
    if (HomeProxy.isRelayUrl(uri) || (!uri.isScheme('http') && !uri.isScheme('https'))) return null;
    final stable = HomeProxy.isHomeUrl(uri) ? uri.replace(port: 0) : uri;
    return sha256.convert(utf8.encode(stable.removeFragment().toString())).toString();
  }

  /// Tracks and images share a budget. Serialize mutations, never
  /// the network requests, so two simultaneous downloads cannot overspend.
  Future<void> _writing = Future.value();

  Future<T> _edit<T>(Future<T> Function() action) {
    final result = _writing.then((_) => action());
    _writing = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Invalidate pending downloads and decoded frames when the owner clears storage.
  int _artworkGeneration = 0;
  int get artworkGeneration => _artworkGeneration;

  @visibleForTesting
  DateTime Function() artworkClock = DateTime.now;

  /// The indexed file for native playback controls after the cover is loaded.
  String? artworkPath(Uri uri) => _artwork[artworkKeyFor(uri)]?.pathIn(dir);

  /// For the first Now Playing update, before readArtwork checks the bytes.
  /// A missing or truncated file can be repaired under the same name.
  Future<String?> cachedArtworkPath(Uri uri) async {
    final key = artworkKeyFor(uri);
    final art = _artwork[key];
    if (art == null) return null;
    final path = art.pathIn(dir);
    final stat = await FileStat.stat(path);
    return stat.size == art.bytes && _artwork[key] == art ? path : null;
  }

  /// Only link a new URI after verifying the indexed file against its HEAD.
  Future<Uint8List?> reuseArtwork(Uri uri, Digest fingerprint, {required int lifetime,
      String? tag, String? modified, String? digest}) => _edit(() async {
    final key = artworkKeyFor(uri);
    final name = '$fingerprint.art';
    if (key == null || !_artworkRefs.containsKey(name)) return null;
    Uint8List? bytes;
    try {
      bytes = await File('${dir.path}/$name').readAsBytes();
    } on FileSystemException {
      // The platform may have reclaimed the file.
    }
    if (bytes == null || sha256.convert(bytes) != fingerprint) {
      await _dropArtwork({name});
      return null;
    }
    await _indexArtwork(key, name, bytes.length, lifetime, tag, modified, digest);
    return bytes;
  });

  Future<CachedArtwork?> readArtwork(Uri uri) async {
    if (_artworkGeneration > 0) await _writing;
    final key = artworkKeyFor(uri);
    final art = _artwork[key];
    if (art == null) return null;
    try {
      final data = await File(art.pathIn(dir)).readAsBytes();
      if (data.length == art.bytes) {
        final now = artworkClock();
        // A fresh hit changes eviction order, not the validation deadline.
        if (now.difference(art.used).inHours >= 1) _artworkChanged();
        art.used = now;
        return (bytes: data, tag: art.tag, modified: art.modified, digest: art.digest,
            lifetime: art.lifetime, age: now.difference(art.checked).inSeconds);
      }
    } on FileSystemException {
      // The file was reclaimed or is unreadable. Re-fetch on the next visit.
    }
    await _edit(() async {
      if (_artwork[key] == art) await _dropArtwork({art.file});
    });
    return null;
  }

  Future<void> validateArtwork(Uri uri) => _edit(() async {
    final art = _artwork[artworkKeyFor(uri)];
    if (art == null) return;
    art.checked = artworkClock();
    _artworkChanged();
  });

  Future<void> removeArtwork(Uri uri) => _edit(() async {
    final art = _artwork.remove(artworkKeyFor(uri));
    if (art == null) return;
    await _deleteUnused(art.file);
    _artworkChanged();
    notifyListeners();
  });

  void _retainArtwork(String name) {
    _artworkRefs[name] = (_artworkRefs[name] ?? 0) + 1;
  }

  Future<void> _deleteUnused(String name) async {
    final remaining = (_artworkRefs[name] ?? 1) - 1;
    if (remaining > 0) {
      _artworkRefs[name] = remaining;
    } else {
      _artworkRefs.remove(name);
      await _delete(File('${dir.path}/$name'));
    }
  }

  Future<bool> keepArtwork(Uri uri, Uint8List data, {String? tag, String? modified, String? digest,
      int lifetime = Duration.secondsPerDay}) => _edit(() async {
    final key = artworkKeyFor(uri);
    if (key == null || data.isEmpty || data.length > storageLimit || !await hasRoomOnDevice) return false;
    final name = '${sha256.convert(data)}.art';
    final file = File('${dir.path}/$name');
    final old = _artwork[key];
    final shared = _artworkRefs.containsKey(name);
    final replaces = old != null && _artworkRefs[old.file] == 1;
    final extra = shared ? 0 : data.length - (replaces ? old.bytes : 0);
    // Browsing must never evict a song or a cover still used by one.
    if (!await _evictFor(extra, artworkOnly: true, protect: old?.file)) return false;
    if (!shared || !await file.exists()) {
      await dir.create(recursive: true);
      final tmp = File('${file.path}.tmp');
      try {
        await tmp.writeAsBytes(data);
        await tmp.rename(file.path);
      } on FileSystemException {
        await _delete(tmp);
        rethrow;
      }
    }
    await _indexArtwork(key, name, data.length, lifetime, tag, modified, digest);
    return true;
  });

  Future<void> _indexArtwork(String key, String name, int length, int lifetime,
      String? tag, String? modified, String? digest) async {
    final old = _artwork[key];
    final now = artworkClock();
    _artwork[key] = _Artwork(name, length, now, now, lifetime, tag, modified, digest);
    if (old?.file != name) {
      _retainArtwork(name);
      if (old != null) await _deleteUnused(old.file);
    }
    _artworkChanged();
    notifyListeners();
  }

  Set<String> _coversOf(Iterable<CacheEntry> tracks) =>
      {for (final e in tracks) ?_artwork[e.artworkKey]?.file};

  int _usage(Iterable<CacheEntry> tracks, {bool includeBrowsing = false, String? keepCover}) {
    final covers = includeBrowsing ? null : _coversOf(tracks);
    if (keepCover != null) covers?.add(keepCover);
    final counted = <String>{};
    var total = tracks.fold<int>(0, (n, e) => n + e.bytes);
    for (final a in _artwork.values) {
      if ((covers == null || covers.contains(a.file)) && counted.add(a.file)) total += a.bytes;
    }
    return total;
  }

  int get bytes => _usage(_entries.values, includeBrowsing: true) +
      _partials.values.fold<int>(0, (total, part) => total + part.bytes);

  PartialTrack? partial(String key) => _partials[key];

  /// Persist the identity and response metadata before writing any audio.
  /// No per-packet index writes are needed.
  Future<void> rememberPartial(String key, PartialTrack part) => _edit(() async {
    if (!enabled || part.cancelWriter == null) return;
    _partials[key] = part;
    await _save();
  });

  /// A different representation now occupies this URL. Keep the old bytes
  /// under their own file identity until a cache clear or budget pressure.
  Future<void> retirePartial(String key, PartialTrack part) => _edit(() async {
    if (_partials[key] != part) return;
    _partials.remove(key);
    _partials[':retired:${part.file.uri.pathSegments.last}'] = part;
    await _save();
  });

  Future<void> _removePartial(String key) async {
    final part = _partials.remove(key);
    if (part == null) return;
    part.cancelWriter?.call();
    await _delete(part.file);
  }

  int get pinnedBytes => _usage(_entries.values.where((e) => e.pinned));

  /// What could be freed without losing anything deliberately kept.
  int get unpinnedBytes => bytes - pinnedBytes;

  /// Nothing more can be kept because pinned music fills the budget. Worth
  /// saying out loud: the cache looks broken otherwise.
  bool get pinnedFillBudget => enabled && budget > 0 && pinnedBytes >= budget;

  File fileOf(CacheEntry e) => File('${dir.path}/${e.file}');

  /// The entry held in [name], for the relay to serve by file name.
  ///
  /// Only names the cache itself minted match, so a name invented by
  /// whoever is on the network reaches nothing — there is no path here to
  /// traverse out of.
  CacheEntry? byFile(String name) {
    for (final e in _entries.values) {
      if (e.file == name) return e;
    }
    return null;
  }

  /// What identifies a track, whichever way it was reached.
  ///
  /// A home's server shows up twice: directly on the LAN when the phone is
  /// at home, and behind the launchpad as
  /// `/h/<home>/u/<host:port>/<path>` otherwise. Both end in the same
  /// `<host:port>/<path>`, so that tail is the identity and a track cached
  /// at home is still recognised from a hotel.
  ///
  /// Null for anything that isn't a server's own URL: a relay URL is
  /// somebody else fetching through us, and a file URL is our own copy.
  static String? keyFor(Uri uri) {
    if (HomeProxy.isRelayUrl(uri)) return null;
    final query = uri.hasQuery ? '?${uri.query}' : '';
    if (HomeProxy.isHomeUrl(uri)) {
      final upstream = RegExp(r'^/h/[^/]+/u/(.+)$').firstMatch(uri.path);
      return upstream == null ? null : '${upstream.group(1)}$query';
    }
    if (!uri.isScheme('http') && !uri.isScheme('https')) return null;
    return '${uri.authority}${uri.path}$query';
  }

  /// Room a batch of new tracks has: the budget less what pins hold, since
  /// pins are the only thing eviction cannot reclaim.
  ///
  /// Used before a download to say so up front, rather than let the last
  /// tracks of an album evict its first ones.
  int get roomForBatch => (budget - pinnedBytes).clamp(0, budget);

  /// The entry for [key], or null. A file that has gone missing — storage
  /// reclaimed by the system, a volume unmounted — is dropped here rather
  /// than reported as a hit, which keeps the index self-healing.
  CacheEntry? entry(String key) {
    final e = _entries[key];
    if (e == null) return null;
    if (!fileOf(e).existsSync()) {
      _entries.remove(key);
      _saveSoon();
      return null;
    }
    return e;
  }

  /// The copy held for [item], whichever of its resources was fetched.
  ///
  /// A server may offer the same track several ways, and the cache holds
  /// one of them; this finds it without the caller having to know which.
  CacheEntry? heldFor(DidlItem item) {
    for (final r in item.resources) {
      final key = keyFor(r.uri);
      if (key == null) continue;
      final held = entry(key);
      if (held != null) return held;
    }
    return null;
  }

  /// The copy to play instead of fetching from home, or null to fetch.
  ///
  /// Away from home a cached copy stands in when it is at least as good as
  /// the one home would have given, and whatever its quality when home
  /// can't be reached at all — something is better than silence. [sinks]
  /// is the output's formats: a cached FLAC beats the MP3 a renderer would
  /// have been sent on quality and is no use to it whatsoever.
  CacheEntry? standIn(
    String key,
    DidlResource wanted, {
    required bool homeReachable,
    bool preferCached = false,
    List<ProtocolInfo>? sinks,
  }) {
    final e = entry(key);
    if (e == null) return null;
    if (sinks != null) {
      final p = e.resource.protocolInfo;
      if (p == null || !sinks.any(p.playableBy)) return null;
    }
    if (preferCached || !homeReachable) return e;
    return e.resource.atLeast(wanted) ? e : null;
  }

  /// Moves [key] to the front of the queue for eviction purposes.
  void touch(String key) {
    final e = _entries[key];
    if (e == null) return;
    _entries[key] = e.copyWith(lastPlayed: DateTime.now());
    _saveSoon();
  }

  Future<void> setPinned(String key, bool pinned) async {
    final e = _entries[key];
    if (e == null || e.pinned == pinned) return;
    _entries[key] = e.copyWith(pinned: pinned);
    await _edit(_save);
    notifyListeners();
  }

  /// Whether [wanted] is worth fetching: not held already, or held in a
  /// copy this one would improve on.
  bool wants(String key, DidlResource wanted) {
    if (!enabled || budget <= 0) return false;
    final held = entry(key);
    return held == null || (key != playingKey?.call() && wanted.isBetterThan(held.resource));
  }

  /// Takes [tmp] into the cache, evicting as needed, and returns the entry.
  ///
  /// Null when it was refused — the cache is off, the device is nearly
  /// full, a copy at least as good is already held, or the budget cannot
  /// make room even by evicting everything it may. [tmp] is deleted either
  /// way: the caller has nowhere else to put it.
  Future<CacheEntry?> adopt(
    File tmp, {
    required String key,
    required DidlResource resource,
    required String didl,
    Set<String> preserve = const {},
  }) => _edit(() async {
    // Keep a registered transfer resumable if a storage check throws.
    final part = _partials[key]?.file.path == tmp.path ? _partials[key] : null;
    Future<CacheEntry?> refuse() async {
      if (part != null) _partials.remove(key);
      await _delete(tmp);
      return null;
    }

    if (!enabled || budget <= 0) return refuse();
    if (!await hasRoomOnDevice) return refuse();
    final size = await tmp.length();
    if (size <= 0 || size > budget) return refuse();

    final held = entry(key);
    final playing = playingKey?.call();
    if (held != null && (key == playing || !resource.isBetterThan(held.resource))) return refuse();
    if (playing != null) preserve = {...preserve, playing};
    // A speculative download must never displace a nearer track.
    final artworkKey = CacheEntry._coverKey(didl);
    final reserved = _entries.values.where((e) => e.key != key && (e.pinned || preserve.contains(e.key)));
    var cover = _artwork[artworkKey]?.file;
    if (size + _usage(reserved, keepCover: cover) > budget) {
      // An upgrade must not sacrifice a pin. A new track can still fit
      // by giving up its browsing image, before displacing any music.
      if (cover == null || held?.pinned == true || size + _usage(reserved) > budget) return refuse();
      cover = null;
    }
    if (held != null) await _remove(held);
    // The partial file already counts towards the budget.
    if (!await _evictFor(size - (part?.bytes ?? 0), preserve: preserve, protect: cover)) return refuse();

    await dir.create(recursive: true);
    final name = '${_nextFile++}${_extensionFor(resource)}';
    try {
      await tmp.rename('${dir.path}/$name');
    } on FileSystemException {
      // Across devices rename fails; copy instead.
      await tmp.copy('${dir.path}/$name');
      await _delete(tmp);
    }
    if (part != null) _partials.remove(key);
    final e = CacheEntry(
      key: key,
      file: name,
      bytes: size,
      resource: resource,
      didl: didl,
      pinned: held?.pinned ?? false,
      artworkKey: artworkKey,
      lastPlayed: DateTime.now(),
    );
    _entries[key] = e;
    await _save();
    notifyListeners();
    return e;
  });

  /// Whether the device has room to spare. Unmeasurable counts as room: a
  /// platform that won't answer shouldn't disable the feature.
  Future<bool> get hasRoomOnDevice async {
    final s = await space();
    return s == null || s.full < brake;
  }

  /// Browsing images and covers without a song are the first candidates.
  /// If a song leaves, only its last reference can release a shared cover.
  Future<bool> _evictFor(int size, {Set<String> preserve = const {}, bool artworkOnly = false,
      String? protect}) async {
    var needed = bytes + size - storageLimit;
    if (needed <= 0) return true;
    final references = <String, int>{};
    for (final e in _entries.values) {
      final file = _artwork[e.artworkKey]?.file;
      if (file != null) references[file] = (references[file] ?? 0) + 1;
    }
    final candidates = <String, _Artwork>{};
    for (final art in _artwork.values) {
      if (art.file == protect || references.containsKey(art.file)) continue;
      final previous = candidates[art.file];
      if (previous == null || art.used.isAfter(previous.used)) candidates[art.file] = art;
    }
    final loose = candidates.values.toList()..sort((a, b) => a.used.compareTo(b.used));
    if (artworkOnly && loose.fold<int>(0, (n, a) => n + a.bytes) < needed) return false;
    final drop = <String>{};
    for (final art in loose) {
      if (needed <= 0) break;
      drop.add(art.file);
      needed -= art.bytes;
    }
    if (!artworkOnly && needed > 0) {
      for (final key in _partials.keys.toList()) {
        if (needed <= 0) break;
        final part = _partials[key]!;
        if (part.cancelWriter != null || preserve.contains(key)) continue;
        needed -= part.bytes;
        await _removePartial(key);
      }
      for (final e in entries.reversed) {
        if (needed <= 0) break;
        if (e.pinned || preserve.contains(e.key)) continue;
        final art = _artwork[e.artworkKey];
        await _remove(e);
        needed -= e.bytes;
        if (art != null) {
          final left = references[art.file]! - 1;
          references[art.file] = left;
          if (left == 0 && needed > 0 && art.file != protect) {
            drop.add(art.file);
            needed -= art.bytes;
          }
        }
      }
    }
    await _dropArtwork(drop);
    return needed <= 0;
  }

  Future<void> _dropArtwork(Set<String> names) async {
    if (names.isEmpty) return;
    _artwork.removeWhere((_, a) => names.contains(a.file));
    for (final name in names) {
      _artworkRefs.remove(name);
    }
    _artworkChanged();
    for (final name in names) {
      await _delete(File('${dir.path}/$name'));
    }
  }

  /// Brings the cache back under the budget, for when the owner lowers it.
  Future<void> trim() => _edit(() async {
    await _evictFor(0, preserve: {?playingKey?.call()});
    await _save();
    notifyListeners();
  });

  Future<void> remove(String key, {bool partialOnly = false}) => _edit(() async {
    final hasPartial = _partials.containsKey(key);
    await _removePartial(key);
    final e = partialOnly ? null : _entries[key];
    if (e == null && !hasPartial) return;
    if (e != null) await _remove(e);
    await _save();
    notifyListeners();
  });

  /// Empties everything but the pins, and returns what that freed.
  ///
  /// The usual way to want space back: whatever was kept on purpose stays,
  /// and what merely accumulated goes.
  Future<int> clearUnpinned() {
    _artworkGeneration++;
    return _edit(() async {
      final before = bytes;
      for (final key in _partials.keys.toList()) {
        if (_entries[key]?.pinned != true) await _removePartial(key);
      }
      for (final held in _entries.values.where((e) => !e.pinned).toList()) {
        await _remove(held);
      }
      final kept = _coversOf(_entries.values);
      await _dropArtwork({for (final a in _artwork.values) if (!kept.contains(a.file)) a.file});
      await _flushArtwork();
      await _save();
      notifyListeners();
      return before - bytes;
    });
  }

  /// Empties the cache, pins included: this is the owner saying so.
  Future<void> clear() {
    _artworkGeneration++;
    return _edit(() async {
      for (final key in _partials.keys.toList()) {
        await _removePartial(key);
      }
      for (final e in _entries.values.toList()) {
        await _remove(e);
      }
      await _dropArtwork({for (final a in _artwork.values) a.file});
      await _flushArtwork();
      await _save();
      notifyListeners();
    });
  }

  Future<void> _remove(CacheEntry e) async {
    _entries.remove(e.key);
    await _delete(fileOf(e));
  }

  static Future<void> _delete(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } on FileSystemException {
      // Already gone, or not ours to delete; the index no longer names it.
    }
  }

  static String _extensionFor(DidlResource r) {
    // The away proxy can convert a .flac URL to an AAC stream.
    if (r.mimeType == 'audio/aac') return '.aac';
    final name = r.uri.pathSegments.lastOrNull ?? '';
    final dot = name.lastIndexOf('.');
    if (dot > 0 && dot >= name.length - 5) return name.substring(dot);
    return switch (r.mimeType) {
      'audio/flac' => '.flac',
      'audio/mpeg' => '.mp3',
      'audio/mp4' => '.m4a',
      'audio/wav' => '.wav',
      'audio/aiff' => '.aiff',
      'audio/ogg' => '.ogg',
      _ => '.bin',
    };
  }

  File get _index => File('${dir.path}/index.json');
  File get _artworkIndex => File('${dir.path}/artwork-index.json');

  Future<void> load() async {
    _entries.clear();
    _partials.clear();
    _artwork.clear();
    _artworkRefs.clear();
    Object? legacyArtwork;
    var musicLoaded = false;
    try {
      final j = jsonDecode(await _index.readAsString()) as Map<String, Object?>;
      for (final row in (j['entries'] as List? ?? const [])) {
        final e = CacheEntry.fromJson((row as Map).cast<String, Object?>());
        if (e != null) _entries[e.key] = e;
      }
      _nextFile = (j['nextFile'] as num?)?.toInt() ?? 1;
      legacyArtwork = j['artwork'];
      musicLoaded = true;
      if (j['partials'] case final Map<String, dynamic> partials) {
        for (final row in partials.entries) {
          try {
            final part = await PartialTrack.restore(dir, row.value);
            if (part != null) _partials[row.key] = part;
          } on Object {
            // A broken prefix must not invalidate unrelated music or pins.
          }
        }
      }
    } on Object {
      // Browsing artwork can exist before the first track is kept.
      _nextFile = 1;
    }
    try {
      final separate = await _artworkIndex.exists();
      final rows = separate ? jsonDecode(await _artworkIndex.readAsString()) : legacyArtwork;
      if (rows case final Map<String, dynamic> images) {
        for (final entry in images.entries) {
          if (_Artwork.fromJson(entry.value) case final art?) _artwork[entry.key] = art;
        }
        if (!separate) _artworkChanged();
      }
    } on Object {
      // An unreadable artwork index must never invalidate music or pins.
      _artwork.clear();
    }
    for (final art in _artwork.values) {
      _retainArtwork(art.file);
    }
    await _forgetStrays(artworkOnly: musicLoaded);
    notifyListeners();
  }

  /// A crash between an image write and the next index flush can leave
  /// orphaned images or rows whose files have already been evicted.
  Future<void> _forgetStrays({required bool artworkOnly}) async {
    if (!await dir.exists()) return;
    final missing = _artworkRefs.keys.toSet();
    final named = {for (final e in _entries.values) e.file, ...reserved};
    await for (final f in dir.list()) {
      if (f is! File) continue;
      final name = f.uri.pathSegments.last;
      if (missing.remove(name) || named.contains(name)) continue;
      if (!artworkOnly || name.endsWith('.art') || name.endsWith('.art.tmp')) await _delete(f);
    }
    await _dropArtwork(missing);
  }

  Future<void> _writeIndex(File file, Object rows) async {
    await dir.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(rows));
    await tmp.rename(file.path);
  }

  Future<void> _save() => _writeIndex(_index, {
        'nextFile': _nextFile,
        'entries': [for (final e in _entries.values) e.toJson()],
        if (_partials.isNotEmpty) 'partials': _partials,
      });

  Timer? _artworkTimer;
  bool _artworkDirty = false;

  // Keep the first deadline even when more images arrive while scrolling.
  void _artworkChanged() {
    _artworkDirty = true;
    _artworkTimer ??= Timer(const Duration(seconds: 3), flushArtwork);
  }

  @override
  void dispose() {
    _artworkTimer?.cancel();
    super.dispose();
  }

  /// Drain earlier edits before saving on suspend or shutdown. Clear already
  /// holds the write queue and calls the same flush directly.
  Future<void> flushArtwork() => _edit(_flushArtwork);

  Future<void> _flushArtwork() async {
    if (!_artworkDirty) return;
    _artworkTimer?.cancel();
    _artworkTimer = null;
    _artworkDirty = false;
    try {
      await _writeIndex(_artworkIndex, _artwork);
    } on FileSystemException catch (error) {
      // Retry on the next change or lifecycle flush, without a busy loop.
      _artworkDirty = true;
      debugPrint('Could not save artwork index: $error');
    }
  }

  /// For changes not worth an await, such as a play touching an entry.
  void _saveSoon() {
    _edit(_save).catchError((_) {});
  }
}
