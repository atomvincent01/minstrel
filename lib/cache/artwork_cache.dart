import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show ImageDescriptor, ImmutableBuffer;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show consolidateHttpClientResponseBytes, listEquals;
import 'package:flutter/widgets.dart';
import 'package:minstrel_core/minstrel_core.dart';

/// AppServices supplies the device cache directory once the home proxy is ready.
ArtworkCache artworkCache = ArtworkCache();

bool isArtworkConnectionError(Object error) =>
    error is SocketException || (error is HttpException && error is! RedirectException);

typedef _Copy = ({Uint8List bytes, String? tag, String? modified, String? digest, int lifetime});

/// One encoded original for all tile sizes. The music store has a separate
/// lifetime and deliberately shares keys between homes, which artwork must not.
class ArtworkCache extends AssetBundle {
  ArtworkCache({this.directory, this.resolveHome, this.budget = 128 * 1024 * 1024});

  final Future<Directory> Function()? directory;
  final Uri? Function(Uri)? resolveHome;
  final int budget;
  late final _client = HttpClient();
  late final _limitedClient = HttpClient()..maxConnectionsPerHost = 4;
  final _limitedOrigins = <String>{};
  final _pending = <Uri, Future<Uint8List>>{};
  final _refreshing = <Uri>{};
  final _changes = StreamController<Uri>.broadcast();
  Stream<Uri> get changes => _changes.stream;

  int _generation = 0;
  Future<bool>? _clearing;
  final _frames = <Uri, ({int version, DateTime? until})>{};
  int _nextVersion = 0;

  // Flutter can reuse a decoded frame without consulting the bundle. Give
  // all sizes a new key after a change, a clear or expiry on a later visit.
  String imageKey(Uri uri) {
    uri = uri.removeFragment();
    final frame = _frames[uri];
    if (frame == null || (frame.until?.isBefore(DateTime.now()) ?? false)) {
      if (_frames.length >= 2048) _frames.remove(_frames.keys.first);
      _frames[uri] = (version: ++_nextVersion, until: null);
    }
    return uri.replace(fragment: _frames[uri]!.version.toString()).toString();
  }

  void _expires(Uri uri, int seconds, int generation) {
    final frame = _frames[uri];
    if (frame == null || generation != _generation) return;
    _frames[uri] = (version: frame.version, until: DateTime.now().add(Duration(seconds: seconds)));
  }

  late final _folder = _open();

  Future<Directory?> _open() async {
    if (directory == null) return null;
    try {
      return Directory('${(await directory!()).path}/artwork-cache');
    } on Exception {
      // A platform without a writable cache can still show network images.
      return null;
    }
  }

  @override
  Future<ByteData> load(String key) async {
    final uri = Uri.parse(key).removeFragment();
    if (_pending[uri] case final pending?) return ByteData.sublistView(await pending);
    final generation = _generation;
    final load = _load(uri, generation);
    _pending[uri] = load;
    try {
      return ByteData.sublistView(await load);
    } finally {
      if (generation == _generation) _pending.remove(uri);
    }
  }

  Future<Uint8List> _load(Uri uri, int generation) async {
    if (_clearing case final clearing?) await clearing;
    final home = HomeProxy.isHomeUrl(uri);
    final target = home && resolveHome != null ? resolveHome!(uri) : uri;
    if (target == null) throw NetworkImageLoadException(statusCode: 404, uri: uri);
    final persist = directory != null && !HomeProxy.isRelayUrl(uri) && (uri.scheme == 'http' || uri.scheme == 'https');
    final folder = persist ? await _folder : null;
    File? file;
    if (folder != null) {
      // Only the loopback port changes at startup. Keep the home, upstream
      // address, escaped path and query, without writing credentials to disk.
      final identity = home ? uri.replace(port: 0) : uri;
      file = File('${folder.path}/${sha256.convert(utf8.encode(identity.toString()))}');
      final saved = await _read(file);
      if (saved != null) {
        final (copy, age) = saved;
        if (generation != _generation) return copy.bytes;
        if (copy.lifetime == 0) return _fetch(uri, target, generation, file, copy);
        if (age >= 0 && age < copy.lifetime) {
          _expires(uri, copy.lifetime - age, generation);
        } else if (_refreshing.add(uri)) {
          _expires(uri, 300, generation); // Retry a failed check on a later visit.
          unawaited(_refresh(uri, target, generation, file, copy));
        }
        return copy.bytes;
      }
    }
    return _fetch(uri, target, generation, file, null);
  }

  // Metadata and bytes share an atomic rename. Interrupted writes cannot
  // leave the validator of one image paired with another image's bytes.
  Future<(_Copy, int)?> _read(File file) async {
    try {
      final data = await file.readAsBytes();
      final end = data.indexOf(10);
      if (end < 0) return null;
      final header = jsonDecode(utf8.decode(data.sublist(0, end)));
      if (header case [int lifetime, String? tag, String? modified, String? digest, int size]) {
        final bytes = Uint8List.sublistView(data, end + 1);
        if (size != bytes.length || size == 0) return null;
        final age = DateTime.now().difference(await file.lastModified()).inSeconds;
        return ((bytes: bytes, tag: tag, modified: modified, digest: digest, lifetime: lifetime), age);
      }
    } on FileSystemException {
      // A miss, including a file reclaimed by the OS.
    } on FormatException {
      // Replace unreadable metadata on the next successful fetch.
    }
    return null;
  }

  Future<void> _refresh(Uri uri, Uri target, int generation, File file, _Copy copy) async {
    try {
      final result = await _fetch(uri, target, generation, file, copy);
      if (listEquals(result, copy.bytes)) return;
    } on NetworkImageLoadException catch (error) {
      if (!_removed(error.statusCode)) return;
    } on IOException {
      return; // Keep a stale cover through a temporary outage.
    } finally {
      if (generation == _generation) _refreshing.remove(uri);
    }
    if (generation != _generation) return;
    _frames.remove(uri);
    _changes.add(uri);
  }

  static bool _removed(int status) => const {401, 403, 404, 410}.contains(status);

  // Use normal parallelism until an artwork server drops a connection.
  Future<Uint8List> _fetch(Uri uri, Uri target, int generation, File? file, _Copy? saved,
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
      final modified = headers[HttpHeaders.lastModifiedHeader]?.firstOrNull;
      final digest = headers['repr-digest']?.firstOrNull;
      if (head || status != HttpStatus.ok) {
        await response.drain<void>();
        if (file != null && (noStore || _removed(status))) {
          await _write(generation, () => _remove(file));
        }
        final same = head && status == HttpStatus.ok && (saved.digest != null
            ? digest == saved.digest
            : modified == saved.modified && response.contentLength == saved.bytes.length);
        if (saved != null && (status == HttpStatus.notModified || same)) {
          if (!noStore && file != null) {
            await _write(generation, () => file.setLastModified(DateTime.now()));
            _expires(uri, saved.lifetime, generation);
          }
          return saved.bytes;
        }
        if (head && (status == 200 || status == 405 || status == 501)) {
          return _fetch(uri, target, generation, file, saved, checked: true);
        }
        throw NetworkImageLoadException(statusCode: status, uri: target);
      }
      final bytes = await consolidateHttpClientResponseBytes(response);
      if (file != null && generation == _generation) {
        if (noStore || bytes.length > budget) {
          await _write(generation, () => _remove(file));
        } else if (await _isImage(bytes)) {
          final maxAge = RegExp(r'\bmax-age\s*=\s*(\d+)').firstMatch(directives)?.group(1);
          const day = Duration.secondsPerDay;
          final lifetime = directives.contains('no-cache') ? 0 : (int.tryParse(maxAge ?? '') ?? day).clamp(0, day);
          final header = [lifetime, headers[HttpHeaders.etagHeader]?.firstOrNull, modified, digest, bytes.length];
          final stored = await _write(generation, () => _save(file, utf8.encode('${jsonEncode(header)}\n'), bytes));
          if (!stored && saved != null) return saved.bytes;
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

  // Serialize only disk mutations. A clear fences off downloads still in
  // flight without making the user wait for a remote server to respond.
  Future<bool> _writes = Future.value(true);
  final _sizes = <String, int>{};
  int _used = 0;
  bool _indexed = false;

  Future<bool> _write(int generation, Future<void> Function() action) =>
      _writes = _writes.then((_) async {
        if (generation != _generation) return false;
        try {
          await action();
          return true;
        } on FileSystemException {
          _indexed = false; // Reconcile on the next save. Still display the download.
          return false;
        }
      });

  Future<void> _remove(File file) async {
    if (await file.exists()) await file.delete();
    _used -= _sizes.remove(file.path) ?? 0;
  }

  Future<void> _save(File file, List<int> header, Uint8List bytes) async {
    final size = bytes.length + header.length;
    if (size > budget) return _remove(file);
    await file.parent.create(recursive: true);
    if (!_indexed) {
      final files = <String, FileStat>{};
      await for (final entry in file.parent.list(followLinks: false)) {
        if (entry is! File) continue;
        if (entry.path.endsWith('.tmp')) {
          await entry.delete();
        } else {
          files[entry.path] = await entry.stat();
        }
      }
      final paths = files.keys.toList()..sort((a, b) => files[a]!.modified.compareTo(files[b]!.modified));
      _sizes.clear();
      _used = 0;
      for (final path in paths) {
        _used += _sizes[path] = files[path]!.size;
      }
      _indexed = true;
    }
    final tmp = File('${file.path}.tmp');
    final out = await tmp.open(mode: FileMode.write);
    try {
      await out.writeFrom(header);
      await out.writeFrom(bytes);
    } finally {
      await out.close();
    }
    await tmp.rename(file.path);
    _used -= _sizes.remove(file.path) ?? 0;
    _used += _sizes[file.path] = size;
    while (_used > budget) {
      await _remove(File(_sizes.keys.first));
    }
  }

  Future<bool> clearArtwork() => _clearing ??= _clear().whenComplete(() => _clearing = null);

  Future<bool> _clear() async {
    ++_generation;
    _frames.clear();
    _pending.clear();
    _refreshing.clear();
    final generation = _generation;
    final folder = await _folder;
    if (folder == null) return false;
    return _write(generation, () async {
      if (await folder.exists()) await folder.delete(recursive: true);
      _sizes.clear();
      _used = 0;
    });
  }
}
