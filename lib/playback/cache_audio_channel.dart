import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

import 'queued_audio_source.dart';

/// Pull one chunk per native read. Each AVAsset request or Media3 data
/// source has an independent cursor, including during gapless preparation.
class CacheAudioChannel {
  static const _channel = MethodChannel('org.minstrelplayer/cache');
  final AudioPlayer _player;
  final _readers = <String, _Reader?>{};

  CacheAudioChannel(this._player) {
    _channel.setMethodCallHandler(_handle);
  }

  Future<Object?> _handle(MethodCall call) async {
    switch (call.method) {
      case 'open':
        final args = call.arguments as Map;
        final reader = args['reader'] as String;
        final id = args['source'] as String;
        final start = args['start'] as int;
        final end = args['end'] as int?;
        final source = _player.audioSources.whereType<QueuedAudioSource>().where(
            (s) => s.uri.isScheme('minstrel-cache') && s.uri.pathSegments.last == id).firstOrNull;
        if (source == null || start < 0 || (end != null && end <= start) || _readers.containsKey(reader)) {
          throw const HttpException('Invalid playback request');
        }
        // close can race an open that is waiting for the first bytes.
        _readers[reader] = null;
        try {
          final closed = Completer<void>();
          final response = await source.request(start, end, closed.future);
          final skip = start - (response.offset ?? 0);
          final available = response.contentLength;
          final limit = end == null ? null : end - start;
          final count = available == null ? null : min(available - skip, limit ?? available);
          if (!_readers.containsKey(reader) || skip < 0 || (count != null && count < 0)) {
            unawaited(response.stream.listen(null).cancel());
            throw const HttpException('Playback request cancelled or out of range');
          }
          _readers[reader] = _Reader(response.stream, skip, count ?? limit, closed);
          return {
            'length': response.sourceLength,
            'offset': start,
            'count': count,
            'type': response.contentType,
            'seekable': response.rangeRequestsSupported,
          };
        } catch (_) {
          _readers.remove(reader);
          rethrow;
        }
      case 'read':
        final reader = _readers[call.arguments];
        if (reader == null) throw const HttpException('Reader closed');
        return reader.read();
      case 'close':
        _close(call.arguments as String);
        return null;
      default:
        throw MissingPluginException();
    }
  }

  void _close(String id) {
    unawaited(_readers.remove(id)?.cancel());
  }

  void dispose() {
    _channel.setMethodCallHandler(null);
    for (final id in _readers.keys.toList()) {
      _close(id);
    }
  }
}

class _Reader {
  final Stream<List<int>> data;
  int skip;
  final int? remaining;
  final Completer<void> closed;
  StreamIterator<Uint8List>? _chunks;

  _Reader(this.data, this.skip, this.remaining, this.closed);

  Future<Uint8List?> read() async {
    final chunks = _chunks ??= StreamIterator(_range());
    return await chunks.moveNext() ? chunks.current : null;
  }

  // Metadata probes often close before the first read. Release their
  // response too, without starting an audio transfer just for the probe.
  Future<void> cancel() {
    closed.complete();
    return _chunks?.cancel() ?? data.listen(null).cancel();
  }

  // A server can ignore Range and send the entire body. Never present its
  // prefix as the requested bytes or feed a decoder past the requested end.
  Stream<Uint8List> _range() async* {
    var count = remaining;
    await for (final chunk in data) {
      if (skip >= chunk.length) {
        skip -= chunk.length;
        continue;
      }
      final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      for (var at = skip; at < bytes.length;) {
        final size = min(min(bytes.length - at, 65536), count ?? 65536);
        if (size == 0) return;
        yield Uint8List.sublistView(bytes, at, at + size);
        at += size;
        if (count != null && (count -= size) == 0) return;
      }
      skip = 0;
    }
    if (skip != 0) throw const HttpException('Incomplete playback range');
  }
}
