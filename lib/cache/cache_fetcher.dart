import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'cache_store.dart';

/// A track the cache would like to hold, remembered until there is a chance
/// to fetch it.
class WantedTrack {
  final String key;
  final DidlResource resource;
  final String didl;

  /// Asked for outright, rather than noted because it was played.
  ///
  /// Requested tracks go first and are fetched wherever the phone is: the
  /// point of asking is usually that you are about to lose the network.
  final bool requested;

  /// Pin it once it is held, if that was asked for at the same time.
  final bool pin;

  /// Failed attempts so far, so a track that cannot be fetched is given up
  /// on rather than retried for ever.
  final int attempts;

  const WantedTrack(
    this.key,
    this.resource,
    this.didl, {
    this.requested = false,
    this.pin = false,
    this.attempts = 0,
  });

  WantedTrack get tried => WantedTrack(key, resource, didl,
      requested: requested, pin: pin, attempts: attempts + 1);

  Map<String, Object?> toJson() => {
        'key': key,
        'res': resourceToJson(resource),
        'didl': didl,
        if (requested) 'requested': true,
        if (pin) 'pin': true,
        if (attempts > 0) 'attempts': attempts,
      };

  static WantedTrack? fromJson(Map<String, Object?> j) {
    final key = j['key'] as String?;
    final didl = j['didl'] as String?;
    final res = resourceFromJson(j['res']);
    if (key == null || didl == null || res == null) return null;
    return WantedTrack(key, res, didl,
        requested: j['requested'] == true,
        pin: j['pin'] == true,
        attempts: (j['attempts'] as num?)?.toInt() ?? 0);
  }
}

/// What became of one wish.
enum _Wish {
  /// Newly asked for.
  queued,

  /// Was already waiting to be fetched.
  waiting,

  /// Already on this device, at this quality or better.
  held,

  /// Nothing here this device could play, so nothing to keep.
  unplayable,
}

/// Fills the cache: with what has been played, and with what has been asked
/// for outright.
///
/// A separate fetch rather than keeping what playback goes past, because
/// playback does not run through this device's cache: a renderer at home
/// fetches from the server itself, so routing music through the phone to
/// catch a copy would make the speakers stop when the phone left the house.
///
/// Tracks noted from playing are fetched only over a connection nobody pays
/// for by the megabyte — at home, or from a server on this network. An
/// album is a few hundred megabytes, and nobody asked for it. Tracks asked
/// for outright are fetched wherever the phone is.
class CacheFetcher extends ChangeNotifier {
  final CacheStore store;
  final HomeProxy proxy;
  final Future<void> Function(Uri)? keepArtwork;

  /// Seams for tests, which have no home and no network.
  @visibleForTesting
  final bool Function(Uri source)? onFreeConnection;
  @visibleForTesting
  final Future<bool> Function(Uri from, File into)? download;

  /// How many tracks to remember. A long enough tail to cover a trip's
  /// worth of listening; past that the oldest wish is not worth keeping.
  static const maxWanted = 300;

  /// Attempts before a track is given up on. A server that is off, or a
  /// track that has been deleted, should not be retried for ever.
  static const maxAttempts = 5;

  CacheFetcher(this.store, this.proxy, {this.keepArtwork, this.onFreeConnection, this.download});

  final List<WantedTrack> _wanted = [];
  // A transient window, in playback order. It must never become a saved
  // request that could run on another network or with a different queue.
  final List<WantedTrack> _ahead = [];
  final Set<String> _window = {};
  WantedTrack? _preloading;
  HttpClient? _preloadClient;
  Future<void> _running = Future.value();
  Future<void> _covers = Future.value();
  Future<void> _saving = Future.value();
  String? _fetching;
  bool _closed = false;

  /// What is still waiting, newest wish first.
  List<WantedTrack> get wanted => List.unmodifiable(_wanted);

  /// Tracks asked for outright and not yet held, for showing progress.
  int get pendingRequests => _wanted.where((w) => w.requested).length;

  /// The track being fetched right now, if any.
  String? get fetching => _fetching;

  File get _queueFile => File('${store.dir.path}/wanted.json');

  /// Notes that [item] was played, so a copy is worth keeping.
  ///
  /// [resource] is the one playback chose, which decides the quality kept.
  void notePlayed(DidlItem item, DidlResource resource) {
    _want(item, resource, requested: false, pin: false);
  }

  /// Replace speculative work, including a transfer overtaken by a skip
  /// or by the current track needing the connection again.
  void preload(Iterable<QueueEntry> entries) {
    _window.clear();
    _ahead.clear();
    for (final entry in entries.take(3)) {
      final r = entry.resource;
      final key = CacheStore.keyFor(r.uri);
      if (key == null || !_window.add(key) || !store.wants(key, playbackQuality(r))) continue;
      _ahead.add(WantedTrack(key, r, entry.item.toDidlLite()));
    }
    final active = _preloading;
    if (active != null) {
      if (_ahead.firstOrNull?.resource == active.resource) {
        _ahead.removeAt(0);
      } else {
        _cancelPreload();
      }
    }
    if (_ahead.isNotEmpty) unawaited(pump());
  }

  void _cancelPreload() {
    _preloading = null;
    _preloadClient?.close(force: true);
  }

  /// Asks for [items] to be kept on this device, whether or not they are
  /// played, and says what became of each.
  ///
  /// Every track is looked at on its own, so a half-finished album tops
  /// itself up rather than being taken for done.
  ///
  /// [pin] keeps them from ever being evicted, and pins what is already
  /// held. Without it they age out like anything else, which for a trip is
  /// usually what is wanted: they are the newest thing in the cache and so
  /// the last to go.
  ({int queued, int waiting, int held, int unplayable}) request(
    Iterable<DidlItem> items, {
    bool pin = false,
  }) {
    var queued = 0;
    var waiting = 0;
    var held = 0;
    var unplayable = 0;
    for (final item in items) {
      final res = ResourceSelector.select(item, _localSinks);
      if (res == null) {
        unplayable++; // no format this device's player accepts
        continue;
      }
      switch (_want(item, res, requested: true, pin: pin)) {
        case _Wish.queued:
          queued++;
        case _Wish.waiting:
          waiting++;
        case _Wish.held:
          held++;
        case _Wish.unplayable:
          unplayable++;
      }
    }
    return (queued: queued, waiting: waiting, held: held, unplayable: unplayable);
  }

  /// What [items] would take up, and what the cache has room for, so a
  /// download that cannot fit can say so before it starts rather than
  /// evict its own first tracks with its last ones.
  ({int bytes, int unknown, int room}) estimate(Iterable<DidlItem> items) {
    var bytes = 0;
    var unknown = 0;
    for (final item in items) {
      final res = ResourceSelector.select(item, _localSinks);
      if (res == null) continue;
      final key = CacheStore.keyFor(res.uri);
      final quality = playbackQuality(res);
      if (key == null || !store.wants(key, quality)) continue; // already held
      if (quality.size case final size? when size > 0) {
        bytes += size;
      } else {
        unknown++;
      }
    }
    return (bytes: bytes, unknown: unknown, room: store.roomForBatch);
  }

  _Wish _want(DidlItem item, DidlResource resource,
      {required bool requested, required bool pin}) {
    final key = CacheStore.keyFor(resource.uri);
    if (key == null) return _Wish.unplayable; // a relay URL, or our own copy
    if (!store.wants(key, requested ? playbackQuality(resource) : resource)) {
      // Already held at this quality or better; pin it if that was asked.
      if (pin) unawaited(store.setPinned(key, true));
      if (requested) _queueCover(key);
      return _Wish.held;
    }
    final had = _wanted.indexWhere((w) => w.key == key);
    // An outright request outranks a note that it was played, and keeping
    // a pin already asked for matters more than the new wish not having it.
    final keepPin = pin || (had >= 0 && _wanted[had].pin);
    final keepRequested = requested || (had >= 0 && _wanted[had].requested);
    if (had >= 0) _wanted.removeAt(had);
    _wanted.insert(
        0, WantedTrack(key, resource, item.toDidlLite(), requested: keepRequested, pin: keepPin));
    if (_wanted.length > maxWanted) _wanted.removeRange(maxWanted, _wanted.length);
    unawaited(_saveQueue());
    notifyListeners();
    unawaited(pump());
    // Asking again for something still waiting has changed nothing worth
    // telling anybody about.
    return had >= 0 ? _Wish.waiting : _Wish.queued;
  }

  static List<ProtocolInfo> get _localSinks =>
      Platform.isAndroid ? LocalSinks.android : LocalSinks.apple;

  /// Fetches what is wanted, one track at a time.
  Future<void> pump() =>
      _running = _running.then((_) => _drain()).catchError((_) {});

  Future<void> _drain() async {
    while (!_closed && (_wanted.isNotEmpty || _ahead.isNotEmpty)) {
      if (!store.enabled || store.budget <= 0) return;
      if (!await store.hasRoomOnDevice) return;
      if (_closed) return;
      final at = _nextIndex();
      final ahead = _ahead.isNotEmpty && (at < 0 || !_wanted[at].requested);
      if (!ahead && at < 0) return;
      final want = ahead ? _ahead.removeAt(0) : _wanted.removeAt(at);
      if (ahead) _preloading = want;
      _fetching = want.key;
      notifyListeners();
      final quality = ahead || want.requested ? playbackQuality(want.resource) : want.resource;
      final held = !store.wants(want.key, quality) || await _fetch(want, ahead);
      _fetching = null;
      if (ahead) {
        _preloading = null;
      } else {
        if (held && want.pin) await store.setPinned(want.key, true);
        if (!held && want.attempts + 1 < maxAttempts) {
          _wanted.add(want.tried); // to the back, to try again later
        }
        await _saveQueue();
      }
      if (held) _queueCover(want.key);
      notifyListeners();
    }
  }

  // Keep the audio queue moving even if the image server is slow.
  void _queueCover(String key) {
    final keep = keepArtwork;
    if (keep == null) return;
    _covers = _covers.then((_) async {
      if (_closed || !store.enabled) return;
      final entry = store.entry(key);
      if (entry == null || entry.artworkKey == null) return;
      try {
        final uri = entry.item.albumArt;
        if (uri != null) await keep(uri).timeout(const Duration(seconds: 8));
      } on Exception {
        // A missing cover does not invalidate a successful audio download.
      }
    });
  }

  /// What to fetch next: anything asked for outright, then whatever was
  /// played that this network is the right one to fetch over.
  int _nextIndex() {
    for (var i = 0; i < _wanted.length; i++) {
      if (_wanted[i].requested) return i;
    }
    for (var i = 0; i < _wanted.length; i++) {
      if (_isFree(_wanted[i].resource.uri)) return i;
    }
    return -1;
  }

  /// Away, the proxy may deliver AAC even for a URL ending in .flac.
  /// Compare with the requested quality but store what actually arrived.
  DidlResource playbackQuality(DidlResource resource) {
    final uri = resource.uri;
    if (!HomeProxy.isHomeUrl(uri) || uri.pathSegments.length < 2) return resource;
    return _converted(resource, proxy.compressionFor(uri.pathSegments[1]));
  }

  static DidlResource _converted(DidlResource resource, String? profile) {
    if (profile == null || !profile.startsWith('aac-')) return resource;
    final rate = int.tryParse(profile.substring(4));
    return DidlResource(
      uri: resource.uri,
      protocolInfo: const ProtocolInfo('http-get', '*', 'audio/aac', '*'),
      duration: resource.duration,
      bitrate: rate == null ? null : rate * 125,
    );
  }

  Future<bool> _fetch(WantedTrack want, bool ahead) async {
    final tmp = File('${store.dir.path}/fetching-${DateTime.now().microsecondsSinceEpoch}');
    try {
      await store.dir.create(recursive: true);
      if (ahead && _preloading != want) return false;
      // A saved URL may name a proxy port from an earlier run.
      final from = proxy.rehome(want.resource.uri);
      final override = download;
      final resource = override == null
          ? await _httpDownload(from, tmp, want.resource, ahead)
          : (await override(from, tmp) ? want.resource : null);
      if (resource == null || (ahead && _preloading != want)) {
        await _discard(tmp);
        return false;
      }
      final kept = await store.adopt(tmp,
          key: want.key, resource: resource, didl: want.didl,
          preserve: want.requested ? const {} : _window.takeWhile((key) => key != want.key).toSet());
      // Another fetch may have won the race, or the server delivered
      // the same encoding we already hold. A pending pin still applies.
      return kept != null || (store.entry(want.key)?.resource.atLeast(resource) ?? false);
    } on Object {
      await _discard(tmp);
      return false;
    }
  }

  /// A whole file or nothing: a part of a track would later look like a hit
  /// and play as a track that stops halfway.
  Future<DidlResource?> _httpDownload(Uri from, File into, DidlResource resource, bool ahead) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    if (ahead) _preloadClient = client;
    try {
      final res = await client.getUrl(from).then((r) => r.close());
      if (res.statusCode != HttpStatus.ok) return null;
      final expected = res.contentLength;
      final sink = into.openWrite();
      try {
        await res.pipe(sink); // closes the sink, even on error
      } on Object {
        return null;
      }
      final written = await into.length();
      if (written == 0 || (expected >= 0 && written != expected)) return null;
      return _converted(resource, res.headers.value('x-minstrel-transcoded'));
    } on Object {
      return null;
    } finally {
      if (ahead) _preloadClient = null;
      client.close(force: true);
    }
  }

  /// Whether fetching [uri] costs nobody anything: a server on this network,
  /// or a home reached over its own network rather than from outside.
  bool _isFree(Uri uri) {
    final override = onFreeConnection;
    if (override != null) return override(uri);
    if (HomeProxy.isHomeUrl(uri)) {
      final seg = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      if (seg.length < 2) return false;
      final status = proxy.status(seg[1]);
      return status.state == HomeState.connected && status.atHome;
    }
    return true; // a server named directly is one on this network
  }

  static Future<void> _discard(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } on FileSystemException {
      // Nothing to clean up.
    }
  }

  Future<void> load() async {
    _wanted.clear();
    try {
      final rows = jsonDecode(await _queueFile.readAsString()) as List;
      for (final row in rows) {
        final w = WantedTrack.fromJson((row as Map).cast<String, Object?>());
        if (w != null) _wanted.add(w);
      }
    } on Object {
      // No queue yet, or one we can't read; the next play rebuilds it.
    }
    // Part-fetched files from a run that was killed mid-download.
    await _sweepPartials();
    notifyListeners();
  }

  Future<void> _sweepPartials() async {
    if (!await store.dir.exists()) return;
    await for (final f in store.dir.list()) {
      if (f is File && f.uri.pathSegments.last.startsWith('fetching-')) {
        await _discard(f);
      }
    }
  }

  /// Waits for the queue file and pending covers, for tests and shutdown.
  @visibleForTesting
  Future<void> get saved => Future.wait([_saving, _covers]);

  /// Writes the queue, serialised so two notes in quick succession cannot
  /// interleave into a half-written file.
  Future<void> _saveQueue() {
    final rows = [for (final w in _wanted) w.toJson()];
    return _saving = _saving.then((_) async {
      try {
        await store.dir.create(recursive: true);
        await _queueFile.writeAsString(jsonEncode(rows));
      } on Object {
        // The queue is a convenience; losing it costs a re-fetch.
      }
    });
  }

  /// Forgets what is still wanted among [keys], leaving everything else.
  void drop(Set<String> keys) {
    _window.removeAll(keys);
    _ahead.removeWhere((w) => keys.contains(w.key));
    if (keys.contains(_preloading?.key)) _cancelPreload();
    final before = _wanted.length;
    _wanted.removeWhere((w) => keys.contains(w.key));
    if (_wanted.length == before) return;
    unawaited(_saveQueue());
    notifyListeners();
  }

  /// Forgets everything still wanted, for when the cache is turned off.
  Future<void> forget() async {
    preload(const []);
    _wanted.clear();
    await _discard(_queueFile);
    notifyListeners();
  }

  void close() {
    _closed = true;
    preload(const []);
  }
}
