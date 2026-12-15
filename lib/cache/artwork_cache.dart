import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show ImageByteFormat, ImageDescriptor, ImmutableBuffer, TargetImageSize, instantiateImageCodecWithSize;

import 'package:flutter/foundation.dart' show consolidateHttpClientResponseBytes, listEquals;
import 'package:flutter/widgets.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'cache_store.dart';

/// AppServices supplies the music store once the home proxy is ready.
ArtworkCache artworkCache = ArtworkCache();

bool isArtworkConnectionError(Object error) =>
    error is SocketException || (error is HttpException && error is! RedirectException);

/// One HTTP and decoding path for browsing and offline music.
class ArtworkCache extends AssetBundle {
  ArtworkCache({this.store, this.resolveHome, this.proxy});

  final CacheStore? store;
  final HomeProxy? proxy;
  final Uri? Function(Uri)? resolveHome;
  late final _client = HttpClient();
  late final _limitedClient = HttpClient()..maxConnectionsPerHost = 4;
  final _limitedOrigins = <String>{};
  final _pending = <(int, String), Future<Uint8List>>{};
  final _refreshing = <(int, Uri)>{};
  final _changes = StreamController<Uri>.broadcast();
  Stream<Uri> get changes => _changes.stream;

  int get _generation => store?.artworkGeneration ?? 0;
  final _frames = <Uri, ({int version, DateTime? until})>{};
  int _nextVersion = 0;

  // Flutter can reuse a decoded frame without consulting the bundle. Give
  // all sizes a new key after a change, a clear or expiry on a later visit.
  String imageKey(Uri uri) => uri.replace(fragment: _version(uri)).toString();

  String _version(Uri uri) {
    uri = uri.removeFragment();
    final frame = _frames[uri];
    if (frame == null || (frame.until?.isBefore(DateTime.now()) ?? false)) {
      if (_frames.length >= 2048) _frames.remove(_frames.keys.first);
      _frames[uri] = (version: ++_nextVersion, until: null);
    }
    return '$_generation-${_frames[uri]!.version}';
  }

  /// The native lists request images lazily. Use the same version as a
  /// Flutter tile so a cleared, replaced or expired image gets a new URL.
  Uri? carUrl(Uri? uri) {
    final server = proxy;
    if (uri == null || server == null) return uri;
    if (CacheStore.artworkKeyFor(uri) == null) return null;
    final generation = _generation;
    return server.carArtwork(_version(uri), () async {
      if (generation != _generation) return null;
      try {
        final data = await load(uri.toString());
        final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
        final codec = await instantiateImageCodecWithSize(
          await ImmutableBuffer.fromUint8List(bytes),
          getTargetSize: (w, h) => w >= h
              ? TargetImageSize(width: w.clamp(1, 512))
              : TargetImageSize(height: h.clamp(1, 512)),
        );
        final frame = await codec.getNextFrame().whenComplete(codec.dispose);
        final png = await frame.image.toByteData(format: ImageByteFormat.png).whenComplete(frame.image.dispose);
        if (png == null || generation != _generation) return null;
        return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
      } on Exception {
        return null; // A missing cover must not hide a playable track.
      }
    });
  }

  void _expires(Uri uri, int seconds, int generation) {
    final frame = _frames[uri];
    if (frame == null || generation != _generation) return;
    _frames[uri] = (version: frame.version, until: DateTime.now().add(Duration(seconds: seconds)));
  }

  @override
  Future<ByteData> load(String key) async {
    final uri = Uri.parse(key).removeFragment();
    final generation = _generation;
    final id = (generation, CacheStore.artworkKeyFor(uri) ?? uri.toString());
    if (_pending[id] case final pending?) return ByteData.sublistView(await pending);
    final load = _load(uri, generation);
    _pending[id] = load;
    try {
      return ByteData.sublistView(await load);
    } finally {
      _pending.remove(id);
    }
  }

  /// A completed music download should have a cover even if its tile has
  /// never been visible. Share any fetch already started by a visible tile.
  Future<void> keep(Uri uri) async {
    if (CacheStore.artworkKeyFor(uri) == null) return;
    await load(uri.toString());
  }

  Future<Uint8List> _load(Uri uri, int generation) async {
    final target = HomeProxy.isHomeUrl(uri) && resolveHome != null ? resolveHome!(uri) : uri;
    if (target == null) throw NetworkImageLoadException(statusCode: 404, uri: uri);
    final cache = store;
    if (cache != null) {
      final copy = await cache.readArtwork(uri);
      if (copy != null) {
        if (generation != _generation) return copy.bytes;
        if (copy.age >= 0 && copy.age < copy.lifetime) {
          _expires(uri, copy.lifetime - copy.age, generation);
        } else if (copy.lifetime == 0 || _refreshing.add((generation, uri))) {
          _expires(uri, 300, generation); // Retry a failed check on a later visit.
          if (copy.lifetime == 0) return _revalidate(uri, target, generation, copy);
          unawaited(_refresh(uri, target, generation, copy));
        }
        return copy.bytes;
      }
    }
    return _fetch(uri, target, generation, null);
  }

  Future<void> _refresh(Uri uri, Uri target, int generation, CachedArtwork copy) async {
    try {
      final result = await _revalidate(uri, target, generation, copy);
      if (listEquals(result, copy.bytes)) return;
    } finally {
      _refreshing.remove((generation, uri));
    }
    if (generation != _generation) return;
    _frames.remove(uri);
    _changes.add(uri);
  }

  Future<Uint8List> _revalidate(Uri uri, Uri target, int generation, CachedArtwork copy) async {
    try {
      return await _fetch(uri, target, generation, copy);
    } on NetworkImageLoadException {
      // A disconnected satellite can report a missing cover even for a known URL.
      return copy.bytes;
    } on IOException {
      return copy.bytes;
    } on TimeoutException {
      return copy.bytes;
    }
  }

  // Use normal parallelism until an artwork server drops a connection.
  Future<Uint8List> _fetch(Uri uri, Uri target, int generation, CachedArtwork? saved,
      {bool checked = false}) async {
    final origin = target.origin;
    final client = _limitedOrigins.contains(origin) ? _limitedClient : _client;
    // Gerbera and MinimServer return the whole image even for an unchanged
    // If-Modified-Since GET. Ask for metadata first on those servers.
    final head = !checked && saved != null && saved.tag == null && (saved.modified != null || saved.digest != null);
    final request = await client.openUrl(head ? 'HEAD' : 'GET', target);
    if (saved?.tag case final tag?) request.headers.set(HttpHeaders.ifNoneMatchHeader, tag);
    try {
      final response = await request.close();
      final status = response.statusCode;
      final headers = response.headers;
      final directives = headers[HttpHeaders.cacheControlHeader]?.join(',').toLowerCase() ?? '';
      final noStore = directives.contains('no-store');
      final cache = store;
      final modified = headers[HttpHeaders.lastModifiedHeader]?.firstOrNull;
      final digest = headers['repr-digest']?.firstOrNull;
      if (head || status != HttpStatus.ok) {
        await response.drain<void>();
        if (noStore && saved != null && (status == HttpStatus.ok || status == HttpStatus.notModified)) {
          return saved.bytes;
        }
        final same = head && status == HttpStatus.ok && (saved.digest != null
            ? digest == saved.digest
            : modified == saved.modified && response.contentLength == saved.bytes.length);
        if (saved != null && (status == HttpStatus.notModified || same)) {
          if (cache != null && generation == _generation) {
            await cache.validateArtwork(uri);
            _expires(uri, saved.lifetime, generation);
          }
          return saved.bytes;
        }
        if (head && (status == 200 || status == 405 || status == 501)) {
          return _fetch(uri, target, generation, saved, checked: true);
        }
        throw NetworkImageLoadException(statusCode: status, uri: target);
      }
      final bytes = await consolidateHttpClientResponseBytes(response);
      if (cache != null && generation == _generation) {
        if (noStore) {
          return saved?.bytes ?? bytes;
        } else if (await _isImage(bytes)) {
          final maxAge = RegExp(r'\bmax-age\s*=\s*(\d+)').firstMatch(directives)?.group(1);
          const day = Duration.secondsPerDay;
          final lifetime = directives.contains('no-cache') ? 0 : (int.tryParse(maxAge ?? '') ?? day).clamp(0, day);
          if (generation != _generation) return bytes;
          try {
            final stored = await cache.keepArtwork(uri, bytes, lifetime: lifetime,
                tag: headers[HttpHeaders.etagHeader]?.firstOrNull, modified: modified, digest: digest);
            if (!stored && saved != null) return saved.bytes;
          } on FileSystemException {
            return saved?.bytes ?? bytes;
          }
          _expires(uri, lifetime, generation);
        } else if (saved != null) {
          return saved.bytes;
        }
      }
      return bytes;
    } on IOException catch (error) {
      if (isArtworkConnectionError(error)) _limitedOrigins.add(origin);
      rethrow;
    }
  }

  // Reject login pages and broken responses without decoding another frame.
  static Future<bool> _isImage(Uint8List bytes) async {
    if (bytes.isEmpty) return false;
    final buffer = await ImmutableBuffer.fromUint8List(bytes);
    try {
      (await ImageDescriptor.encoded(buffer)).dispose();
      return true;
    } on Exception {
      return false;
    } finally {
      buffer.dispose();
    }
  }
}
