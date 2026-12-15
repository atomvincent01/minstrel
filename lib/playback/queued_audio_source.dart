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
class QueuedAudioSource extends StreamAudioSource {
  final QueueEntry entry;
  final DidlResource Function(QueueEntry) resolve;
  final http.Client client;
  final CacheFetcher? cache;
  DidlResource? _playing;
  Future<ProgressiveDownload?>? _transfer;

  QueuedAudioSource(this.entry, this.resolve, this.client, {this.cache});

  Uri? get cachedOrigin =>
      _playing?.uri.isScheme('file') == true || _transfer != null ? entry.resource.uri : null;

  /// On an explicit resume the decoder can safely reopen a different
  /// encoding at the saved time. Never splice it into an open byte range.
  bool get canResumeFromFile => _playing != null && cachedOrigin == null && resolve(entry).uri.isScheme('file');

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    if (_playing == null || start == null || start == 0) {
      _playing = resolve(entry);
      _transfer = _playing!.uri.isScheme('file') ? null : cache?.open(entry);
    }
    var resource = _playing!;
    final pending = _transfer;
    ProgressiveDownload? download;
    try {
      download = await pending;
      if (download?.cancelled == true) throw const HttpException('Cancelled cache read');
    } on Object {
      if (_transfer == pending) {
        _transfer = null;
        _playing = null;
      }
      rethrow;
    }
    // A preload can finish while the available disk space is checked.
    if (pending != null && download == null && _transfer == pending) {
      _transfer = null;
      resource = _playing = resolve(entry);
    }
    final file = resource.uri.isScheme('file') ? File.fromUri(resource.uri) : null;
    final type = resource.mimeType ?? 'application/octet-stream';
    if (file != null || download != null) {
      final length = file == null ? download!.length : await file.length();
      // A conversion may not have a known length until it completes.
      final from = length == null ? 0 : start ?? 0;
      final to = length == null ? null : (end ?? length).clamp(0, length);
      if (to != null && from >= to) throw const HttpException('Invalid playback range');
      return StreamAudioResponse(
        rangeRequestsSupported: length != null,
        sourceLength: length,
        contentLength: to == null ? null : to - from,
        offset: length == null ? null : start,
        stream: file?.openRead(from, to) ?? download!.read(from, to),
        contentType: download?.mimeType ?? type,
      );
    }
    final request = http.Request('GET', resource.uri);
    if (start != null) {
      request.headers[HttpHeaders.rangeHeader] = 'bytes=$start-${end == null ? '' : end - 1}';
    }
    final response = await client.send(request);
    final partial = response.statusCode == HttpStatus.partialContent;
    final span = AudioByteRange.parse(response.headers[HttpHeaders.contentRangeHeader], response.contentLength);
    if (response.statusCode != HttpStatus.ok && (!partial || span == null)) {
      await response.stream.listen(null).cancel();
      throw HttpException('Could not stream track (${response.statusCode})');
    }
    final from = partial ? span!.start : null;
    return StreamAudioResponse(
      rangeRequestsSupported: partial || response.headers[HttpHeaders.acceptRangesHeader] == 'bytes',
      sourceLength: partial ? span!.total : response.contentLength,
      contentLength: from == null ? response.contentLength : span!.end - from + 1,
      offset: from,
      stream: response.stream,
      contentType: response.headers[HttpHeaders.contentTypeHeader] ?? type,
    );
  }
}
