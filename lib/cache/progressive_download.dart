import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:minstrel_core/minstrel_core.dart';

import 'partial_track.dart';

/// One writer per track. Readers can seek independently, but never see a byte
/// before the write completes. Only a gap-free file becomes an offline entry.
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
  int _cursor = 0;
  int? _seek;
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
      var first = true;
      while (end == null || at < end) {
        final available = part.endAt(at);
        if (at == available) {
          if (_finished || cancelled) break;
          // Only a new reader can redirect the writer. A reader left
          // waiting at the old position must not undo the player's seek.
          if (first && length != null && at != _cursor && at != _seek && at < length!) {
            _seek = at;
            _client?.close(force: true);
            retryNow();
          }
          first = false;
          await (_changed ??= Completer<void>()).future;
          continue;
        }
        first = false;
        final size = min(65536, min(available, end ?? available) - at);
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
      writer = await file.open(mode: part.bytes > 0 ? FileMode.append : FileMode.write);
      if (cancelled) return false;
      _cursor = part.endAt(0);
      if (part.bytes > 0) {
        if (await writer.length() != part.extent || cancelled) return false;
        _ready.complete(true);
      }
      var delay = const Duration(milliseconds: 500);
      while (!cancelled) {
        if (_suspended) {
          _retry = Completer<void>();
          await _retry!.future;
          continue;
        }
        final before = part.bytes;
        if (before == length) return true;
        _cursor = part.endAt(_seek ?? _cursor);
        _seek = null;
        if (_cursor == length) _cursor = part.endAt(0);
        final start = _cursor;
        final stop = part.nextStart(start);
        // Persist the gap boundaries before extending the physical file.
        // On restart its length must never be mistaken for a full track.
        if (part.writingFrom != null || start > part.extent) {
          part.writingFrom = start;
          await remember?.call(part);
          if (cancelled || _suspended || _seek != null) continue;
        }
        final client = _client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
        try {
          final request = await client.getUrl(uri).timeout(timeout);
          if (HomeProxy.isHomeUrl(uri)) request.headers.set(HomeProxy.cacheRequestHeader, '1');
          request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          if (start > 0 || stop != null) {
            request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-${stop == null ? '' : stop - 1}');
            if (part.tag != null) request.headers.set(HttpHeaders.ifRangeHeader, part.tag!);
          }
          final response = await request.close().timeout(timeout);
          if (cancelled || _suspended || _seek != null) continue;
          final status = response.statusCode;
          if (status >= 500 || status == HttpStatus.requestTimeout || status == HttpStatus.tooManyRequests ||
              (status == HttpStatus.notFound && (before > 0 || playing))) {
            throw const HttpException('Audio temporarily unavailable');
          }
          if (!_accept(response, start, stop)) return false;
          if (!_ready.isCompleted) {
            await remember?.call(part);
            if (cancelled) return false;
            _ready.complete(true);
          }
          _cursor = status == HttpStatus.ok ? 0 : start;
          await writer.setPosition(_cursor);
          await for (final data in response.timeout(timeout)) {
            if (cancelled) return false;
            if (!await _store(writer, data)) return false;
            if (_seek != null || _suspended) break;
          }
          // A clean EOF also establishes the length of a chunked stream.
          // Reuse it if adoption needs another attempt after a storage error.
          if (length == null && _cursor > 0 && _cursor == part.extent && !cancelled && !_suspended) {
            part.length = _cursor;
          }
          if (part.bytes == length) return true;
          if (_cursor == stop || _cursor == length) continue;
        } on IOException catch (error) {
          if (error is FileSystemException) rethrow;
        } on TimeoutException {
          // A silent socket can survive a mobile network change.
        } finally {
          client.close(force: true);
          _client = null;
        }
        if (_suspended || _seek != null) continue;
        if (cancelled) return false;
        if (part.bytes > before) delay = const Duration(milliseconds: 500);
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

  // A server can ignore Range. Verify any bytes it replays, including
  // previously downloaded sections beyond a gap, before using new data.
  Future<bool> _store(RandomAccessFile writer, List<int> data) async {
    if (_cursor + data.length > (length ?? limit)) return false;
    var offset = 0;
    while (offset < data.length) {
      final known = part.endAt(_cursor);
      final available = known > _cursor;
      final boundary = available ? known : part.nextStart(_cursor) ?? length ?? limit;
      final count = min(data.length - offset, boundary - _cursor);
      if (available) {
        final prior = await writer.read(count);
        if (prior.length != count) return false;
        for (var i = 0; i < count; i++) {
          if (prior[i] != data[offset + i]) return false;
        }
      } else {
        await writer.writeFrom(data, offset, offset + count);
        part.record(_cursor, _cursor + count);
        _wake();
      }
      _cursor += count;
      offset += count;
    }
    return true;
  }

  bool _accept(HttpClientResponse response, int start, int? stop) {
    final headers = response.headers;
    final encoding = headers.value('x-minstrel-transcoded');
    final type = headers.contentType?.mimeType;
    final tag = headers.value(HttpHeaders.etagHeader);
    if (_ready.isCompleted &&
        (encoding != profile || type != mimeType || (part.tag != null && part.tag != tag))) {
      return false;
    }
    if (response.statusCode == HttpStatus.partialContent && (start > 0 || stop != null)) {
      final range = AudioByteRange.of(response);
      if (range == null || range.start != start) return false;
      final total = range.total;
      if (total == null || total > limit || (length != null && length != total) || range.end != (stop ?? total) - 1) {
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
