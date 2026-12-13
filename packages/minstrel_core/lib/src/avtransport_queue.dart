import 'dart:async';

import 'protocol_info.dart';
import 'services.dart';
import 'renderer_held_queue.dart' show normaliseUri;
import 'renderer_queue.dart';

/// Plays a queue on an AVTransport renderer.
///
/// The control point owns the queue; the renderer only ever holds the
/// current track and, when it supports SetNextAVTransportURI, the next one,
/// so that it can move between them without a gap. Without SetNext the
/// session starts each track itself when the previous one stops, which
/// leaves a short gap.
///
/// State is polled rather than evented, which keeps the phone from having
/// to accept incoming connections.
class AvTransportQueue implements RendererQueue {
  final AVTransport transport;
  final RenderingControl? renderingControl;
  final List<ProtocolInfo> sinks;
  final bool supportsSetNext;
  final Duration pollInterval;

  final _status = StreamController<RendererStatus>.broadcast();
  RendererStatus _last = RendererStatus.idle;

  List<QueueEntry> _queue = [];
  int _index = -1;
  QueueEntry? _nextQueued;
  bool _nextKnown = true;
  int _nextRevision = 0;
  Future<void>? _sendingNext;
  int _retryIntervals = 1;
  DateTime? _retryAt;
  QueueRepeat _repeat = QueueRepeat.off;
  bool _userStopped = true;
  bool _busy = false; // a track change is in progress; ignore STOPPED
  int _command = 0;
  int _selection = 0;
  Future<void> _transportIdle = Future.value();
  QueueEntry? _retryStart;
  bool _sawPlaying = false; // STOPPED only means 'ended' after PLAYING
  int _unknownUriPolls = 0;
  Timer? _timer;

  AvTransportQueue({
    required this.transport,
    required this.sinks,
    required this.supportsSetNext,
    this.renderingControl,
    this.pollInterval = const Duration(seconds: 1),
  });

  @override
  Stream<RendererStatus> get status => _status.stream;
  @override
  RendererStatus get current => _last;
  @override
  List<QueueEntry> get queue => List.unmodifiable(_queue);
  @override
  bool get heldByRenderer => false;
  @override
  int get index => _index;

  @override
  Future<void> playQueue(List<QueueEntry> entries, {int startIndex = 0}) async {
    _queue = List.of(entries);
    if (_queue.isEmpty) return stop();
    await _startAt(startIndex.clamp(0, _queue.length - 1));
  }

  /// The renderer only knows its current (and next) track, so this can only
  /// follow a saved queue that contains what it's playing.
  @override
  Future<bool> attach(List<QueueEntry> saved, {bool readOnly = false}) async {
    final state = await transport.transportState();
    final pos = await transport.positionInfo();
    final uri = pos.trackUri;
    if (uri == null || uri.isEmpty) return false;
    final target = normaliseUri(uri);
    final i = saved.indexWhere((e) => normaliseUri(e.resource.uri.toString()) == target);
    if (i < 0) return false;

    _queue = List.of(saved);
    _index = i;
    final active = state == TransportState.playing ||
        state == TransportState.paused ||
        state == TransportState.transitioning;
    // Neither SetNext nor the STOPPED fallback may drive an observed queue.
    _userStopped = readOnly || !active;
    _sawPlaying = state == TransportState.playing;
    _unknownUriPolls = 0;
    _resetNext();
    if (!_userStopped) await _queueNext();
    _emit(RendererStatus(
        state: state,
        index: i,
        position: pos.position ?? Duration.zero,
        duration: pos.duration ?? saved[i].item.duration));
    _ensurePolling();
    return true;
  }

  @override
  Future<void> insert(int at, List<QueueEntry> entries) async {
    if (entries.isEmpty) return;
    final previous = _nextEntry;
    at = at.clamp(0, _queue.length);
    _queue.insertAll(at, entries);
    if (_index >= 0 && at <= _index) _index += entries.length;
    await _requeueNext(previous);
  }

  @override
  Future<void> removeAt(int at) async {
    if (at < 0 || at >= _queue.length) return;
    final previous = _nextEntry;
    _queue.removeAt(at);
    if (at < _index) {
      _index--;
    } else if (at == _index) {
      if (at < _queue.length && !_userStopped) {
        await _startAt(at);
      } else {
        _index = at < _queue.length ? at : _queue.length - 1;
        if (at >= _queue.length) await stop();
        _resetNext();
      }
      return;
    }
    await _requeueNext(previous);
  }

  @override
  Future<void> move(int from, int to) async {
    if (from == _index || from < 0 || from >= _queue.length) return;
    to = to.clamp(0, _queue.length - 1);
    final previous = _nextEntry;
    final e = _queue.removeAt(from);
    if (from < _index) _index--;
    _queue.insert(to, e);
    if (to <= _index) _index++;
    await _requeueNext(previous);
  }

  /// The track after the current one changed; tell the renderer.
  Future<void> _requeueNext(QueueEntry? previous) async {
    if (identical(previous, _nextEntry)) return;
    _resetNext(knownEmpty: false);
    if (_index >= 0) await _queueNext();
  }

  @override
  Future<void> reorder(List<QueueEntry> entries, int index) async {
    final previous = _nextEntry;
    _queue = List.of(entries);
    _index = index;
    _emit(_last.copyWith(index: index));
    await _requeueNext(previous);
  }

  @override
  Future<void> setRepeat(QueueRepeat mode) async {
    if (mode == _repeat) return;
    final previous = _nextEntry;
    _repeat = mode;
    await _requeueNext(previous);
  }

  /// The track to play when the current one ends, or null to stop.
  ///
  /// Repeating one track is left to [_poll], which starts it again once it
  /// stops: sent as its own next, the renderer would play it again only
  /// once, as nothing tells us it went round.
  int? get _following {
    if (_repeat == QueueRepeat.one || _queue.isEmpty) return null;
    final n = _index + 1;
    if (n < _queue.length) return n;
    return _repeat == QueueRepeat.all ? 0 : null;
  }

  QueueEntry? get _nextEntry {
    final n = _following;
    // Repeating a queue of one is handled when it stops.
    return _index < 0 || n == null || n == _index ? null : _queue[n];
  }

  @override
  Future<void> skipTo(int i) async {
    if (i < 0 || i >= _queue.length) return;
    await _startAt(i);
  }

  @override
  Future<void> next() => skipTo(_index + 1);

  @override
  Future<void> previous() async {
    // Restart the current track unless near its start, as most players do.
    if (_last.position > const Duration(seconds: 3) || _index <= 0) {
      await seek(Duration.zero);
    } else {
      await skipTo(_index - 1);
    }
  }

  @override
  Future<void> play() async {
    _userStopped = false;
    if (_last.state == TransportState.stopped && _index >= 0) {
      await _startAt(_index);
    } else {
      await _control((_) => transport.play());
    }
    _ensurePolling();
  }

  @override
  Future<void> pause() {
    _retryStart = null;
    _sawPlaying = false;
    return _control((_) => transport.pause());
  }

  @override
  Future<void> stop() async {
    _selection++;
    _userStopped = true;
    _retryStart = null;
    await _control((_) => transport.stop());
  }

  @override
  Future<void> seek(Duration position) async {
    if (!_status.isClosed) await transport.seek(position);
  }

  // Finish an outstanding transport command before sending its replacement.
  // Pause or Play following a skip must address the newly selected track.
  Future<void> _control(Future<void> Function(int) action) {
    final command = ++_command;
    _busy = true;
    final work = _transportIdle.then((_) async {
      if (!_status.isClosed) await action(command);
    }).whenComplete(() {
      if (command == _command) _busy = false;
    });
    _transportIdle = work.then<void>((_) {}, onError: (Object _) {});
    return work;
  }

  Future<void> _startAt(int i) async {
    final e = _queue[i];
    final selection = ++_selection;
    _index = i;
    _userStopped = false;
    _sawPlaying = false;
    _retryStart = null;
    _resetNext();
    // The phone is still controlling playback while the renderer loads
    // the track. Keep that state until its next transport report.
    _emit(RendererStatus(state: TransportState.transitioning, index: i,
        position: Duration.zero, duration: e.item.duration));
    try {
      await _control((command) async {
        final pending = _sendingNext;
        if (pending != null) await pending;
        if (selection != _selection || _status.isClosed) return;
        await transport.setUri(e.resource.uri, e.didl);
        if (command == _command) await transport.play();
      });
    } finally {
      _ensurePolling();
    }
    await _queueNext();
  }

  void _resetNext({bool knownEmpty = true}) {
    _nextRevision++;
    _nextQueued = null;
    _nextKnown = knownEmpty;
    _retryAt = null;
    _retryIntervals = 1;
  }

  bool get _needsNext => supportsSetNext && !_busy && !_userStopped && !_status.isClosed &&
      (!_nextKnown || !identical(_nextQueued, _nextEntry)) &&
      !(_retryAt?.isAfter(DateTime.now()) ?? false);

  Future<void> _queueNext() =>
      _sendingNext ??= _sendNext().whenComplete(() { _sendingNext = null; });

  Future<void> _sendNext() async {
    while (_needsNext) {
      final next = _nextEntry;
      final revision = _nextRevision;
      final command = _command;
      var sent = true;
      try {
        await transport.setNextUri(next?.resource.uri, next?.didl ?? '');
      } on Exception {
        sent = false;
      }
      if (command != _command) return;
      if (revision == _nextRevision) {
        _nextKnown = sent;
        if (sent) {
          _nextQueued = next;
          _retryAt = null;
          _retryIntervals = 1;
        } else {
          _retryAt = DateTime.now().add(pollInterval * _retryIntervals);
          _retryIntervals = (_retryIntervals * 2).clamp(1, 32);
        }
        return;
      }
      // The queue changed while the request was on the wire. Only the
      // latest target may be recorded or sent after it.
      _nextKnown = false;
    }
  }

  void _ensurePolling() {
    if (_status.isClosed) return;
    _timer ??= Timer.periodic(pollInterval, (_) => _poll());
  }

  bool _polling = false;

  Future<void> _poll() async {
    if (_polling || _busy) return;
    _polling = true;
    try {
      final command = _command;
      var state = await transport.transportState();
      final pos = await transport.positionInfo();
      if (command != _command || _busy || _status.isClosed) return;

      // Did the renderer move on to the track we queued with SetNext?
      final at = _indexOfUri(pos.trackUri);
      if (at != null && at != _index) {
        // The phone may have gone to sleep before its first PLAYING poll.
        // A URI we preloaded can still have played to the end in that time.
        final followedBeforeFirstPoll = _last.state == TransportState.transitioning &&
            identical(_nextQueued, _queue[at]);
        _index = at;
        _resetNext();
        _unknownUriPolls = 0;
        if (state == TransportState.stopped && !_userStopped && (_sawPlaying || followedBeforeFirstPoll)) {
          // State and URI came from separate requests. STOPPED may
          // belong to the previous track. Confirm what the new one does.
          state = TransportState.transitioning;
          _sawPlaying = false;
          _retryStart = _currentEntry;
        }
      } else if (at == null && pos.trackUri != null && pos.trackUri!.isNotEmpty) {
        // Allow a couple of polls for renderers that report the URI late.
        _unknownUriPolls++;
      } else {
        _unknownUriPolls = 0;
      }
      final detached = _unknownUriPolls >= 3;
      final duration = pos.duration ?? _currentEntry?.item.duration;
      final position = pos.position ?? Duration.zero;
      if (state == TransportState.playing) {
        _sawPlaying = true;
        _retryStart = null;
      } else if (state == TransportState.paused) {
        _sawPlaying = false;
        _retryStart = null;
      }

      // With no usable SetNext the renderer stops between tracks. Expose
      // this as a handoff while SetURI/Play runs, including on iOS where
      // a stopped status would also pause the phone's background audio.
      if (state == TransportState.stopped && !_userStopped && _unknownUriPolls == 0) {
        // The phone may have slept through the whole preloaded track.
        // WiiM reports its stopped position in whole seconds.
        if (_retryStart != null && identical(_retryStart, _currentEntry) &&
            duration != null && duration.inSeconds > 0 && position.inSeconds >= duration.inSeconds) {
          _retryStart = null;
          _sawPlaying = true;
        }
        final retry = _retryStart;
        final next = _repeat == QueueRepeat.one ? _index : _following;
        final n = retry == null ? (_sawPlaying ? next : null) : _queue.indexOf(retry);
        if (n != null && n >= 0) {
          final target = _queue[n];
          final start = _startAt(n);
          final attempt = _command;
          try {
            await start;
          } on Exception {
            // A lost Play response can still mean PLAYING. Check the
            // renderer before repeating this handoff, at most once.
            if (retry == null && _command == attempt) _retryStart = target;
          }
          return;
        }
        if (_sawPlaying) _userStopped = true; // end of queue
      }

      _emit(RendererStatus(
        state: state,
        index: _index,
        position: position,
        duration: duration,
        detached: detached,
      ));

      if (state == TransportState.playing && _unknownUriPolls == 0 && _needsNext) unawaited(_queueNext());
    } on Object catch (error) {
      if (!_last.connectionLost && isRendererConnectionError(error)) {
        _emit(_last.copyWith(connectionLost: true));
      }
    } finally {
      _polling = false;
    }
  }

  QueueEntry? get _currentEntry =>
      _index >= 0 && _index < _queue.length ? _queue[_index] : null;

  int? _indexOfUri(String? uri) {
    if (uri == null || uri.isEmpty) return null;
    final target = normaliseUri(uri);
    // Check the expected positions first; queues may repeat a track.
    for (final i in [_index, _index + 1]) {
      if (i >= 0 && i < _queue.length && normaliseUri(_queue[i].resource.uri.toString()) == target) {
        return i;
      }
    }
    for (var i = 0; i < _queue.length; i++) {
      if (normaliseUri(_queue[i].resource.uri.toString()) == target) return i;
    }
    return null;
  }

  void _emit(RendererStatus s) {
    _last = s;
    if (!_status.isClosed) _status.add(s);
  }

  @override
  Future<void> dispose() async {
    _command++;
    _selection++;
    _userStopped = true;
    _timer?.cancel();
    _timer = null;
    final closed = _status.close();
    final pending = _sendingNext;
    if (pending != null) await pending;
    await _transportIdle;
    await closed;
  }
}
