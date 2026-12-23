// just_audio 0.10.6 marks its custom byte source and response experimental.
// Keep that API isolated here so playlists can resolve files lazily.
// ignore_for_file: experimental_member_use

import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../cache/cache_fetcher.dart';
import '../cache/progressive_download.dart';

/// Let the native gapless playlist prepare the track when it needs it.
/// A copy may have arrived (or been evicted) since the queue was loaded.
/// Never splice another encoding into the middle of a range request.
class QueuedAudioSource extends ProgressiveAudioSource {
  final QueueEntry entry;
  final DidlResource Function(QueueEntry) resolve;
  final http.Client? client;
  final CacheFetcher? cache;
  DidlResource? _playing;
  Future<ProgressiveDownload?>? _transfer;

  final void Function()? onSourceChanged;
  bool? _cached;
  bool _storageFailed = false;
  bool _needsRestart = false;

  void _restart({required bool direct}) {
    _needsRestart = true;
    _storageFailed = direct;
    _transfer = null;
    _playing = null;
    _report(null);
  }
  bool get missing => !completeFile && (cache?.isMissing(entry) ?? false);
  int _failures = 0;
  bool get blocked => _failures >= ProgressiveDownload.failureLimit ||
      missing || (!completeFile && (cache?.blocked(entry) ?? false));
  bool? get playingFromCache => blocked ? null : _cached;
  bool get completeFile => _playing?.uri.isScheme('file') == true;

  void stopRetries() {
    _failures = ProgressiveDownload.failureLimit;
    _report(null);
  }

  void retry() {
    if (!blocked || missing) return;
    cache?.retry(entry);
    _failures = 0;
    _needsRestart = false;
    if (uri.isScheme('file')) {
      _cached = true;
    } else {
      _playing = null;
    }
    _transfer = null;
  }

  // The decoder can open a known file itself. A future item that is still
  // downloading uses a private, process-local reader, never an HTTP proxy.
  static int _nextId = 0;
  QueuedAudioSource(this.entry, this.resolve, this.client, {this.cache, this.onSourceChanged, DidlResource? file})
      : _playing = file,
        _cached = file == null ? null : true,
        super(file?.uri ?? Uri.parse('minstrel-cache:///${++_nextId}'));

  void _report(bool? cached) {
    if (_cached == cached && !blocked) return;
    _cached = cached;
    onSourceChanged?.call();
  }

  Uri? get cachedOrigin =>
      _playing?.uri.isScheme('file') == true || _transfer != null ? entry.resource.uri : null;

  /// On an explicit resume the decoder can safely reopen a different
  /// encoding at the saved time. Never splice it into an open byte range.
  bool get needsReopen {
    final resolved = resolve(entry).uri;
    return resolved != uri && (resolved.isScheme('file') || uri.isScheme('file'));
  }

  Future<StreamAudioResponse> request([int? start, int? end, Future<void>? closed]) async {
    if (blocked) {
      _report(null);
      throw const HttpException('Track no longer available');
    }
    if (_needsRestart && (start ?? 0) != 0) {
      throw const HttpException('Reopen the track before switching representations');
    }
    _needsRestart = false;
    if (_playing == null || start == null || start == 0) {
      _playing = _storageFailed ? entry.resource : resolve(entry);
      _transfer = _storageFailed || _playing!.uri.isScheme('file') ? null : cache?.open(entry);
    }
    final pending = _transfer;
    var resource = _playing!;
    try {
      final download = await pending;
      if (download?.cancelled == true) throw const HttpException('Cancelled cache read');
      // A preload can finish while the available disk space is checked.
      if (pending != null && download == null && _transfer == pending) {
        _transfer = null;
        resource = _playing = resolve(entry);
      }
      final file = resource.uri.isScheme('file') ? File.fromUri(resource.uri) : null;
      if (file != null || download != null) {
        final length = file == null ? download!.length : await file.length();
        // A conversion may not have a known length until it completes.
        final from = length == null ? 0 : start ?? 0;
        final to = length == null ? null : (end ?? length).clamp(0, length);
        if (to != null && from >= to) throw const HttpException('Invalid playback range');
        if (_playing == resource && _transfer == pending) _report(true);
        return StreamAudioResponse(
          rangeRequestsSupported: length != null,
          sourceLength: length,
          contentLength: to == null ? null : to - from,
          offset: length == null ? null : start,
          stream: _read(file?.openRead(from, to) ?? download!.read(from, to, closed: closed), pending),
          contentType: download?.mimeType ?? resource.mimeType ?? 'application/octet-stream',
        );
      }
    } on FileSystemException {
      if (_transfer != pending || _playing != resource || !entry.resource.isHttp || missing) rethrow;
      _restart(direct: true);
      if ((start ?? 0) != 0) rethrow;
      _needsRestart = false;
      resource = _playing = entry.resource;
    } on Object {
      if (_transfer == pending) {
        _transfer = null;
        _playing = null;
        _report(null);
      }
      rethrow;
    }
    final client = this.client;
    if (client == null) throw const HttpException('Cached file unavailable');
    final request = http.Request('GET', resource.uri);
    if (start != null) {
      request.headers[HttpHeaders.rangeHeader] = 'bytes=$start-${end == null ? '' : end - 1}';
    }
    var response = await client.send(request);
    // HomeProxy already handles this for paired sources, including when
    // the native player streams directly. A LAN URL bypasses that proxy.
    if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
        start != null && !HomeProxy.isHomeUrl(resource.uri)) {
      await response.stream.listen(null).cancel();
      response = await client.send(http.Request('GET', resource.uri));
    }
    final partial = response.statusCode == HttpStatus.partialContent;
    final span = AudioByteRange.parse(response.headers[HttpHeaders.contentRangeHeader], response.contentLength);
    final type = response.headers[HttpHeaders.contentTypeHeader];
    if ((response.statusCode != HttpStatus.ok && (!partial || span == null || span.start != (start ?? 0))) ||
        response.contentLength == 0 || ProgressiveDownload.errorDocument(type?.split(';').first.trim().toLowerCase())) {
      if (!ProgressiveDownload.temporary(response.statusCode) && _playing == resource && _transfer == null) {
        _failures++;
        _report(null);
      }
      await response.stream.listen(null).cancel();
      throw HttpException('Could not stream track (${response.statusCode})');
    }
    final from = partial ? span!.start : null;
    if (_playing == resource && _transfer == null) {
      _failures = 0;
      _report(false);
    }
    return StreamAudioResponse(
      rangeRequestsSupported: partial || response.headers[HttpHeaders.acceptRangesHeader] == 'bytes',
      sourceLength: partial ? span!.total : response.contentLength,
      contentLength: from == null ? response.contentLength : span!.end - from + 1,
      offset: from,
      stream: response.stream,
      contentType: type ?? resource.mimeType ?? 'application/octet-stream',
    );
  }

  Stream<List<int>> _read(Stream<List<int>> data, Future<ProgressiveDownload?>? pending) async* {
    try {
      await for (final chunk in data) {
        yield chunk;
      }
    } on Object catch (error) {
      final transfer = await pending;
      if (transfer != null && (transfer.missing || transfer.changed || transfer.unavailable)) await transfer.kept;
      if (_transfer == pending) {
        final direct = error is FileSystemException && entry.resource.isHttp && !missing &&
            (transfer?.cancelled != true || transfer?.storageError != null);
        if (direct || transfer?.changed == true) {
          _restart(direct: direct);
        } else {
          _report(null);
        }
      }
      rethrow;
    }
  }
}
