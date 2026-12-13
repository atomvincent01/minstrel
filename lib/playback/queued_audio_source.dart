// just_audio 0.10.6 marks its custom byte source and response experimental.
// Keep that API isolated here so playlists can resolve files lazily.
// ignore_for_file: experimental_member_use

import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:minstrel_core/minstrel_core.dart';

/// Let the native gapless playlist prepare the track when it needs it.
/// A copy may have arrived (or been evicted) since the queue was loaded.
/// Never splice another encoding into the middle of a range request.
class QueuedAudioSource extends StreamAudioSource {
  final QueueEntry entry;
  final DidlResource Function(QueueEntry) resolve;
  final http.Client client;
  DidlResource? _playing;

  QueuedAudioSource(this.entry, this.resolve, this.client);

  Uri? get cachedOrigin => _playing?.uri.isScheme('file') == true ? entry.resource.uri : null;

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    if (_playing == null || start == null || start == 0) _playing = resolve(entry);
    final resource = _playing!;
    final type = resource.mimeType ?? 'application/octet-stream';
    if (resource.uri.isScheme('file')) {
      final file = File.fromUri(resource.uri);
      final length = await file.length();
      final from = start ?? 0;
      final to = (end ?? length).clamp(0, length);
      if (from >= to) throw const HttpException('Invalid playback range');
      return StreamAudioResponse(
        sourceLength: length,
        contentLength: to - from,
        offset: start,
        stream: file.openRead(from, to),
        contentType: type,
      );
    }

    final request = http.Request('GET', resource.uri);
    if (start != null) {
      request.headers[HttpHeaders.rangeHeader] = 'bytes=$start-${end == null ? '' : end - 1}';
    }
    final response = await client.send(request);
    final partial = response.statusCode == HttpStatus.partialContent;
    final span = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$')
        .firstMatch(response.headers[HttpHeaders.contentRangeHeader] ?? '');
    if (response.statusCode != HttpStatus.ok && (!partial || span == null)) {
      await response.stream.listen(null).cancel();
      throw HttpException('Could not stream track (${response.statusCode})');
    }
    final from = partial ? int.parse(span!.group(1)!) : null;
    return StreamAudioResponse(
      rangeRequestsSupported: partial || response.headers[HttpHeaders.acceptRangesHeader] == 'bytes',
      sourceLength: partial ? int.tryParse(span!.group(3)!) : response.contentLength,
      contentLength: from == null ? response.contentLength : int.parse(span!.group(2)!) - from + 1,
      offset: from,
      stream: response.stream,
      contentType: response.headers[HttpHeaders.contentTypeHeader] ?? type,
    );
  }
}
