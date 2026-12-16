import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show consolidateHttpClientResponseBytes, listEquals;
import 'package:flutter/widgets.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'cache_store.dart';
import 'representation_digest.dart';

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
  final _digestSupport = <String, Future<bool>>{};
  late final _indexedDigests = store?.hasArtworkDigests ?? false;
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
  Uri? carUrl(Uri? uri, {IconData? placeholder}) {
    final server = proxy;
    if (server == null) return placeholder == null ? uri : null;
    if (uri == null || CacheStore.artworkKeyFor(uri) == null) {
      if (placeholder == null) return null;
      return server.carArtwork('icon-${placeholder.codePoint}', () => _iconPng(placeholder));
    }
    final generation = _generation;
    final version = _version(uri);
    final id = placeholder == null ? version : '$version-${placeholder.codePoint}';
    return server.carArtwork(id, () async {
      if (generation != _generation) return null;
      try {
        final data = await load(uri.toString());
        final bytes = Uint8List.sublistView(data);
        final codec = await ui.instantiateImageCodecWithSize(
          await ui.ImmutableBuffer.fromUint8List(bytes),
          getTargetSize: (w, h) => w >= h
              ? ui.TargetImageSize(width: w.clamp(1, 512))
              : ui.TargetImageSize(height: h.clamp(1, 512)),
        );
        final frame = await codec.getNextFrame().whenComplete(codec.dispose);
        final png = await _png(frame.image);
        if (generation != _generation) return null;
        if (png != null) return png;
      } on Exception {
        // A missing cover must not hide a playable track.
      }
      if (placeholder == null || generation != _generation) return null;
      // Let the next visit retry the real icon even if the car cached the fallback.
      if (_version(uri) == version) _frames.remove(uri.removeFragment());
      return _iconPng(placeholder);
    });
  }

  static Future<Uint8List?> _png(ui.Image image) async {
    final png = await image.toByteData(format: ui.ImageByteFormat.png).whenComplete(image.dispose);
    return png == null ? null : Uint8List.sublistView(png);
  }

  // Both native menus need an image, even for the phone's built-in icons.
  static Future<Uint8List?> _iconPng(IconData icon) async {
    const side = 128;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..drawColor(const Color(0xff514478), BlendMode.src);
    final glyph = TextPainter(
      text: TextSpan(
        text: String.fromCharCode(icon.codePoint),
        style: TextStyle(fontFamily: icon.fontFamily, fontSize: 88, height: 1, color: const Color(0xffffffff)),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    glyph.paint(canvas, Offset((side - glyph.width) / 2, (side - glyph.height) / 2));
    glyph.dispose();
    final picture = recorder.endRecording();
    return _png(await picture.toImage(side, side).whenComplete(picture.dispose));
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
          final refresh = _refresh(uri, target, generation, copy);
          if (copy.lifetime == 0) return refresh;
          unawaited(refresh);
        }
        return copy.bytes;
      }
    }
    return _fetch(uri, target, generation, null);
  }

  Future<Uint8List> _refresh(Uri uri, Uri target, int generation, CachedArtwork copy) async {
    final background = copy.lifetime != 0;
    try {
      final result = await _fetch(uri, target, generation, copy);
      if (background && generation == _generation && !listEquals(result, copy.bytes)) {
        _frames.remove(uri);
        _changes.add(uri);
      }
      return result;
    } on NetworkImageLoadException {
      // A disconnected satellite can report a missing cover even for a known URL.
      return copy.bytes;
    } on IOException {
      return copy.bytes;
    } on TimeoutException {
      return copy.bytes;
    } finally {
      if (background) _refreshing.remove((generation, uri));
    }
  }

  // Learn support from a normal GET when the cache is cold. Concurrent
  // track URLs wait for that first image, then check only the headers.
  Future<Uint8List> _fetch(Uri uri, Uri target, int generation, CachedArtwork? saved) async {
    final cache = store;
    // With only an ETag, a conditional GET can validate or replace in one
    // request. With both validators, HEAD also works on servers returning
    // 200 for unchanged images instead of honoring If-None-Match with 304.
    if (cache == null || CacheStore.artworkKeyFor(uri) == null || (saved?.tag != null && saved?.digest == null)) {
      return _request(uri, target, generation, saved);
    }
    final home = HomeProxy.lanParts(uri);
    final server = home == null ? target.origin : '${home.home}/${home.url.origin}';
    final known = _digestSupport[server];
    final first = known == null ? Completer<bool>() : null;
    if (first != null) _digestSupport[server] = first.future;
    final probe = known == null
        ? _indexedDigests || saved?.digest != null
        : await known.timeout(const Duration(seconds: 8), onTimeout: () => false);
    final head = probe || (saved != null && (saved.modified != null || saved.digest != null));
    try {
      return await _request(uri, target, generation, saved, head: head, discover: first);
    } finally {
      if (first != null && !first.isCompleted) {
        _digestSupport.remove(server);
        first.complete(false);
      }
    }
  }

  Future<Uint8List> _request(Uri uri, Uri target, int generation, CachedArtwork? saved,
      {bool head = false, bool wantDigest = false, Completer<bool>? discover}) async {
    final origin = target.origin;
    final client = _limitedOrigins.contains(origin) ? _limitedClient : _client;
    final cache = store;
    try {
      final request = await client.openUrl(head ? 'HEAD' : 'GET', target);
      if (head || wantDigest || discover != null) RepresentationDigest.request(request.headers);
      if (!wantDigest && saved?.tag != null) request.headers.set(HttpHeaders.ifNoneMatchHeader, saved!.tag!);
      final response = head ? await request.close().timeout(const Duration(seconds: 8),
          onTimeout: () {
            request.abort();
            throw TimeoutException('Artwork validation timed out');
          }) : await request.close();
      final status = response.statusCode;
      final headers = response.headers;
      final directives = headers[HttpHeaders.cacheControlHeader]?.join(',').toLowerCase() ?? '';
      final noStore = directives.contains('no-store');
      final modified = headers[HttpHeaders.lastModifiedHeader]?.firstOrNull;
      final digest = headers['repr-digest']?.join(',');
      final fingerprint = status == HttpStatus.ok ? RepresentationDigest.read(headers) : null;
      if (discover != null && (status == HttpStatus.ok || status == 405 || status == 501)) {
        if (head || fingerprint == null) discover.complete(fingerprint != null);
      }
      // Keep the previous representation and its validators intact.
      if (noStore && saved != null && (status == HttpStatus.ok || status == HttpStatus.notModified)) {
        await response.drain<void>();
        return saved.bytes;
      }
      if (head || status != HttpStatus.ok) {
        await response.drain<void>();
        final same = head && status == HttpStatus.ok && saved != null &&
            _matches(saved, response, fingerprint, digest, modified);
        if (saved != null && (status == HttpStatus.notModified || same)) {
          if (cache != null && generation == _generation) {
            await cache.validateArtwork(uri);
            _expires(uri, saved.lifetime, generation);
          }
          return saved.bytes;
        }
        if (head && fingerprint != null && !noStore && generation == _generation) {
          // Share the transfer, never the first URL's validators or a stale
          // response. Each URL must match the bytes actually stored.
          final id = (generation, 'sha256:$fingerprint');
          final pending = _pending[id];
          if (pending == null) {
            final load = _byDigest(uri, target, generation, saved, headers, directives, fingerprint);
            _pending[id] = load;
            try {
              return await load;
            } finally {
              _pending.remove(id);
            }
          }
          try {
            await pending;
          } on Exception {
            // Another URL may still work if the first resource disappeared.
          }
          return _byDigest(uri, target, generation, saved, headers, directives, fingerprint);
        }
        if (head && (status == 200 || status == 405 || status == 501 || saved == null)) {
          return _request(uri, target, generation, saved);
        }
        throw NetworkImageLoadException(statusCode: status, uri: target);
      }
      final bytes = await consolidateHttpClientResponseBytes(response);
      if (!noStore && cache != null && generation == _generation) {
        if (await _isImage(bytes)) {
          final lifetime = _lifetime(directives);
          if (generation != _generation) return bytes;
          try {
            final stored = await cache.keepArtwork(uri, bytes, lifetime: lifetime,
                tag: headers[HttpHeaders.etagHeader]?.firstOrNull, modified: modified, digest: digest);
            if (!stored && saved != null) return saved.bytes;
          } on FileSystemException {
            return saved?.bytes ?? bytes;
          }
          _expires(uri, lifetime, generation);
          if (discover != null && !discover.isCompleted) discover.complete(true);
        } else if (saved != null) {
          return saved.bytes;
        }
      }
      return bytes;
    } on IOException catch (error) {
      if (isArtworkConnectionError(error)) _limitedOrigins.add(origin);
      if (head && saved == null) return _request(uri, target, generation, saved);
      rethrow;
    } on TimeoutException {
      if (head && saved == null) return _request(uri, target, generation, saved);
      rethrow;
    }
  }

  Future<Uint8List> _byDigest(Uri uri, Uri target, int generation, CachedArtwork? saved,
      HttpHeaders headers, String directives, Digest fingerprint) async {
    final lifetime = _lifetime(directives);
    if (generation == _generation) {
      final bytes = await store!.reuseArtwork(uri, fingerprint, lifetime: lifetime,
          tag: headers[HttpHeaders.etagHeader]?.firstOrNull,
          modified: headers[HttpHeaders.lastModifiedHeader]?.firstOrNull,
          digest: headers['repr-digest']?.join(','));
      if (bytes != null) {
        _expires(uri, lifetime, generation);
        return bytes;
      }
    }
    return _request(uri, target, generation, saved, wantDigest: true);
  }

  static bool _matches(CachedArtwork saved, HttpClientResponse response, Digest? fingerprint,
      String? digest, String? modified) {
    if (fingerprint != null) return sha256.convert(saved.bytes) == fingerprint;
    if (saved.tag != null) return saved.tag == response.headers[HttpHeaders.etagHeader]?.firstOrNull;
    if (saved.digest != null) return digest == saved.digest;
    return modified != null && modified == saved.modified && response.contentLength == saved.bytes.length;
  }

  static int _lifetime(String directives) {
    final maxAge = RegExp(r'\bmax-age\s*=\s*(\d+)').firstMatch(directives)?.group(1);
    const day = Duration.secondsPerDay;
    return directives.contains('no-cache') ? 0 : (int.tryParse(maxAge ?? '') ?? day).clamp(0, day);
  }

  // Reject login pages and broken responses without decoding another frame.
  static Future<bool> _isImage(Uint8List bytes) async {
    if (bytes.isEmpty) return false;
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      (await ui.ImageDescriptor.encoded(buffer)).dispose();
      return true;
    } on Exception {
      return false;
    } finally {
      buffer.dispose();
    }
  }
}
