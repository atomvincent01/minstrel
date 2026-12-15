import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:minstrel_core/minstrel_core.dart';

import 'partial_track.dart';

/// One writer per track. Readers can seek independently, but never see a byte
/// before the write completes. The growing prefix is not an offline entry.
class ProgressiveDownload {
  final Uri uri;
  PartialTrack part;
  File get file => part.file;
  final Duration timeout;
  final int limit;
  final _ready = Completer<bool>();
  bool _cancelled = false;
  Completer<void>? _retry;
  Completer<void>? _changed;
  HttpClient? _client;
  int get _written => part.bytes;
  bool _finished = false;
  String? get profile => part.profile;
  String? get mimeType => part.mimeType;
  int? get length => part.length;
  bool _playing = false;
  bool _suspended = false;
  late final Future<bool> kept;

  ProgressiveDownload(this.uri, File file, this.limit,
      {this.timeout = const Duration(seconds: 25)}) : part = PartialTrack(file);

  Future<bool> get ready => _ready.future;
  bool get cancelled => _cancelled;
  bool get playing => _playing;
  bool get suspended => _suspended;

  void promote() {
    if (_playing) return;
    _playing = true;
    retryNow();
  }

  /// Losing an eligible network is not a change of playlist. Hold the
  /// speculative prefix without using a socket or spending retry attempts.
  void suspend() {
    if (playing || cancelled || _suspended) return;
    retryNow();
    _suspended = true;
    _client?.close(force: true);
  }

  void retryNow() {
    _suspended = false;
    _retry?.complete();
    _retry = null;
  }

  void cancel() {
    if (cancelled) return;
    _cancelled = true;
    if (!_ready.isCompleted) _ready.complete(false);
    retryNow();
    _client?.close(force: true);
    _wake();
  }

  void _wake() {
    _changed?.complete();
    _changed = null;
  }

  Stream<List<int>> read(int start, int? end) async* {
    // The writer renames the file on adoption. An open descriptor keeps
    // referring to the same bytes across that rename on iOS and Android.
    RandomAccessFile reader;
    try {
      reader = await file.open();
    } on PathNotFoundException {
      if (!await kept) rethrow;
      reader = await file.open();
    }
    try {
      await reader.setPosition(start);
      var at = start;
      while (end == null || at < end) {
        if (at >= _written) {
          if (_finished || cancelled) break;
          await (_changed ??= Completer<void>()).future;
          continue;
        }
        final size = min(65536, min(_written, end ?? _written) - at);
        final data = await reader.read(size);
        if (data.isEmpty) throw const FileSystemException('Incomplete cache read');
        at += data.length;
        yield data;
      }
    } finally {
      await reader.close();
    }
  }

  /// Retry a broken transfer without ever replacing the bytes already
  /// consumed by a decoder. A stalled body is as much an outage as a reset.
  Future<bool> write({Future<void> Function(PartialTrack)? remember}) async {
    RandomAccessFile? writer;
    try {
      writer = await file.open(mode: _written > 0 ? FileMode.append : FileMode.write);
      if (cancelled) return false;
      if (_written > 0) {
        if (await writer.length() != _written || cancelled) return false;
        _ready.complete(true);
        if (_written == length) return true;
      }
      var delay = const Duration(milliseconds: 500);
      while (!cancelled) {
        if (_suspended) {
          _retry = Completer<void>();
          await _retry!.future;
          continue;
        }
        final before = _written;
        final client = _client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
        try {
          final request = await client.getUrl(uri).timeout(timeout);
          if (HomeProxy.isHomeUrl(uri)) request.headers.set(HomeProxy.cacheRequestHeader, '1');
          request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          if (before > 0) {
            request.headers.set(HttpHeaders.rangeHeader, 'bytes=$before-');
            if (part.tag != null) request.headers.set(HttpHeaders.ifRangeHeader, part.tag!);
          }
          final response = await request.close().timeout(timeout);
          final status = response.statusCode;
          if (status >= 500 || status == HttpStatus.requestTimeout || status == HttpStatus.tooManyRequests ||
              (status == HttpStatus.notFound && (_written > 0 || playing))) {
            throw const HttpException('Audio temporarily unavailable');
          }
          if (cancelled || !_accept(response)) return false;
          if (before > 0) await writer.setPosition(before);
          if (!_ready.isCompleted) {
            await remember?.call(part);
            if (cancelled) return false;
            _ready.complete(true);
          }
          // Some servers ignore Range. Verify the replayed prefix before
          // appending anything, including for a restarted AAC conversion.
          var skip = status == HttpStatus.ok ? before : 0;
          if (skip > 0) await writer.setPosition(0);
          await for (final data in response.timeout(timeout)) {
            if (cancelled) return false;
            final offset = min(data.length, skip);
            if (offset > 0) {
              final prior = await writer.read(offset);
              if (prior.length != offset) return false;
              for (var i = 0; i < offset; i++) {
                if (prior[i] != data[i]) return false;
              }
              skip -= offset;
            }
            if (offset == data.length) continue;
            final next = _written + data.length - offset;
            if (next > (length ?? limit)) return false;
            await writer.writeFrom(data, offset);
            part.bytes = next;
            _wake();
          }
          if (skip == 0 && _written > 0 && (length == null || _written == length)) return true;
        } on IOException catch (error) {
          if (error is FileSystemException) rethrow;
        } on TimeoutException {
          // A silent socket can survive a mobile network change.
        } finally {
          client.close(force: true);
          _client = null;
        }
        if (_suspended) continue;
        if (cancelled) return false;
        if (_written > before) delay = const Duration(milliseconds: 500);
        _retry = Completer<void>();
        await _retry!.future.timeout(delay, onTimeout: () {});
        _retry = null;
        delay = Duration(milliseconds: min(delay.inMilliseconds * 2, 8000));
      }
      return false;
    } finally {
      if (!_ready.isCompleted) _ready.complete(false);
      _finished = true;
      _wake();
      await writer?.close();
    }
  }

  bool _accept(HttpClientResponse response) {
    final headers = response.headers;
    final encoding = headers.value('x-minstrel-transcoded');
    final type = headers.contentType?.mimeType;
    final tag = headers.value(HttpHeaders.etagHeader);
    if (_ready.isCompleted &&
        (encoding != profile || type != mimeType || (part.tag != null && part.tag != tag))) {
      return false;
    }
    if (response.statusCode == HttpStatus.partialContent && _written > 0) {
      final range = AudioByteRange.of(response);
      if (range == null || range.start != _written) return false;
      final total = range.total;
      if (total == null || total > limit || (length != null && length != total) || range.end != total - 1) {
        return false;
      }
      part.length = total;
    } else if (response.statusCode == HttpStatus.ok) {
      final size = response.contentLength;
      if (size == 0 || size > limit || (size > 0 && length != null && size != length)) return false;
      if (size > 0) part.length = size;
    } else {
      return false;
    }
    if (tag != null && !tag.startsWith('W/')) part.tag = tag;
    part.profile = encoding;
    part.mimeType = type;
    return true;
  }
}
