import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

import '../app_services.dart';
import '../cache/cache_store.dart';

/// One subscription per list, independent of the output and of position ticks.
class PlayingTrackList extends StatefulWidget {
  final List<DidlObject> tracks;
  final Widget Function(int playingIndex) builder;

  const PlayingTrackList({super.key, required this.tracks, required this.builder});

  @override
  State<PlayingTrackList> createState() => _PlayingTrackListState();
}

class _PlayingTrackListState extends State<PlayingTrackList> {
  final _player = AppServices.instance.player;

  // A replacement queue can start at the same index with the same play state.
  // Use the original item even when the actual URL belongs to a cache or relay.
  late final _playing = Rx.combineLatest2(
    _player.playbackState,
    _player.queue,
    (PlaybackState state, List<MediaItem> _) {
      final index = state.queueIndex;
      final entries = _player.entries;
      if (index == null || index < 0 || index >= entries.length) return null;
      final phase = switch (state.processingState) {
        AudioProcessingState.ready => state.playing ? _Phase.playing : _Phase.paused,
        AudioProcessingState.loading || AudioProcessingState.buffering => _Phase.buffering,
        _ => null,
      };
      return phase == null ? null : (entries[index].item, phase);
    },
  ).distinct();

  @override
  Widget build(BuildContext context) => StreamBuilder<(DidlItem, _Phase)?>(
    stream: _playing,
    builder: (_, snapshot) {
      final current = snapshot.data;
      return _TrackStatus(
        phase: current?.$2,
        child: widget.builder(_playingIndex(widget.tracks, current?.$1)),
      );
    },
  );
}

enum _Phase {
  playing('Now playing', Icons.play_arrow_rounded),
  paused('Paused', Icons.pause_rounded),
  buffering('Buffering', Icons.hourglass_empty_rounded);

  const _Phase(this.label, this.icon);
  final String label;
  final IconData icon;
}

// The active marker shares the list's subscription, including when its row
// stays the same but the output pauses, resumes or starts buffering.
class _TrackStatus extends InheritedWidget {
  const _TrackStatus({required this.phase, required super.child});
  final _Phase? phase;

  @override
  bool updateShouldNotify(_TrackStatus oldWidget) => phase != oldWidget.phase;
}

// Prefer the actual row, then its server occurrence. Only fall back to the
// recording when looking at another listing, e.g. the album behind a playlist.
int _playingIndex(List<DidlObject> rows, DidlItem? current) {
  if (current == null || !current.isAudio) return -1;
  final exact = rows.indexOf(current);
  if (exact >= 0) return exact;
  final source = current.refId ?? current.id;
  int? reference;
  int? resource;
  late final keys = _audioKeys(current).toSet();
  for (final (index, row) in rows.indexed) {
    if (row is! DidlItem || !row.isAudio) continue;
    final sameId = current.id.isNotEmpty && row.id == current.id;
    final sameParent = row.parentId == current.parentId;
    if (row.serverUdn != null && current.serverUdn != null) {
      if (row.serverUdn != current.serverUdn) continue;
      if (sameId) return index;
      if (sameParent) continue;
      if (source.isNotEmpty && (row.refId ?? row.id) == source) reference ??= index;
    }
    // Without server identity, require matching audio before trusting row IDs.
    final sameRow = sameId && sameParent;
    if (reference != null || (resource != null && !sameRow) || keys.isEmpty) continue;
    if (_audioKeys(row).any(keys.contains)) {
      if (sameRow) return index;
      resource ??= index;
    }
  }
  return reference ?? resource ?? -1;
}

Iterable<String> _audioKeys(DidlItem item) => item.resources
    .where((r) => r.mimeType?.startsWith('audio/') ?? true)
    .map((r) => CacheStore.keyFor(r.uri)).nonNulls;

/// A visual playback indicator, independent of the audio signal.
class PlayingBars extends StatefulWidget {
  const PlayingBars({super.key});

  @override
  State<PlayingBars> createState() => _PlayingBarsState();
}

class _PlayingBarsState extends State<PlayingBars> with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));
  late _Phase _phase;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _phase = context.dependOnInheritedWidgetOfExactType<_TrackStatus>()?.phase ?? _Phase.playing;
    if (_phase != _Phase.playing || MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: _phase.label,
    child: RepaintBoundary(
      child: DecoratedBox(
        decoration: BoxDecoration(color: const Color(0xB8000000), borderRadius: BorderRadius.circular(4)),
        child: Center(child: _controller.isAnimating
            ? CustomPaint(size: const Size(18, 18), painter: _BarsPainter(_controller))
            : Icon(_phase.icon, color: Colors.white, size: 20)),
      ),
    ),
  );
}

class _BarsPainter extends CustomPainter {
  final Animation<double> phase;
  _BarsPainter(this.phase) : super(repaint: phase);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 3; i++) {
      final x = 3.0 + i * 6;
      final height = 8 + 6 * math.sin(2 * math.pi * phase.value * (i + 2) + i * 2);
      canvas.drawLine(Offset(x, 16), Offset(x, 16 - height), paint);
    }
  }

  @override
  bool shouldRepaint(_BarsPainter oldDelegate) => oldDelegate.phase != phase;
}
