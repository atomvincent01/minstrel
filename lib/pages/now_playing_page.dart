import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';

import '../app_services.dart';
import '../playback/renderer_output.dart';
import '../playback/system_volume.dart';
import '../widgets/cover_art.dart';
import '../widgets/format_chip.dart';
import '../widgets/output_picker.dart';
import '../widgets/playing_track.dart';
import '../widgets/track_info.dart';

class NowPlayingPage extends StatelessWidget {
  const NowPlayingPage({super.key});

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        actions: [
          StreamBuilder<PlaybackState>(
            stream: player.playbackState,
            builder: (context, snap) {
              final i = snap.data?.queueIndex;
              final entries = player.entries;
              if (i == null || i < 0 || i >= entries.length) return const SizedBox.shrink();
              final entry = entries[i];
              return IconButton(
                tooltip: 'Track info',
                icon: const Icon(Icons.info_outline),
                onPressed: () => showTrackInfo(context, entry.item, resource: entry.resource),
              );
            },
          ),
          IconButton(
            tooltip: 'Queue',
            icon: const Icon(Icons.queue_music),
            onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const _QueuePage())),
          ),
        ],
      ),
      body: StreamBuilder<MediaItem?>(
        stream: player.mediaItem,
        builder: (context, snap) {
          final item = snap.data;
          if (item == null) return const Center(child: Text('Nothing playing'));
          final composer = item.extras?['composer'] as String?;
          // Everything on one screen, no scrolling: the cover takes the
          // height the rest leaves, and long titles are cut short.
          return Padding(
            padding: EdgeInsets.fromLTRB(32, 0, 32, 8 + MediaQuery.paddingOf(context).bottom),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, box) {
                      final size = math.min(box.maxWidth, box.maxHeight - 16).clamp(0.0, 420.0);
                      return size < 80 ? const SizedBox.shrink() : Center(child: CoverArt(item.artUri, size: size));
                    },
                  ),
                ),
                if (composer != null)
                  Text(
                    composer,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(color: theme.colorScheme.primary),
                  ),
                Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleLarge),
                if (item.artist != null)
                  Text(item.artist!, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleSmall),
                if (item.album != null)
                  Text(
                    item.album!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                const SizedBox(height: 8),
                _Progress(duration: item.duration),
                const PlaybackControls(),
                ListenableBuilder(
                  listenable: player.outputListenable,
                  builder: (context, _) => Column(
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (item.extras?['format'] case final String format)
                            Flexible(
                              child: FormatChip(format: format, others: item.extras?['otherFormats'] as String?),
                            ),
                          const SizedBox(width: 8),
                          ActionChip(
                            avatar: Icon(player.output.isLocal ? Icons.smartphone : Icons.speaker, size: 18),
                            label: Text(player.output.name),
                            onPressed: () => showOutputPicker(context),
                          ),
                        ],
                      ),
                      if (player.output is RendererOutput)
                        _Volume(key: ValueKey(player.output.id), output: player.output as RendererOutput)
                      else if (player.output.isLocal)
                        const _PhoneVolume(),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _Progress extends StatefulWidget {
  final Duration? duration;

  const _Progress({required this.duration});

  @override
  State<_Progress> createState() => _ProgressState();
}

class _ProgressState extends State<_Progress> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    return StreamBuilder<Duration>(
      stream: player.positions,
      builder: (context, snap) {
        final pos = snap.data ?? Duration.zero;
        final dur = widget.duration ?? Duration.zero;
        final max = dur.inMilliseconds.toDouble();
        final value = _dragging ?? pos.inMilliseconds.toDouble().clamp(0.0, max);
        return Column(
          children: [
            Slider(
              value: max == 0 ? 0 : value,
              max: max == 0 ? 1 : max,
              onChanged: max == 0 ? null : (v) => setState(() => _dragging = v),
              onChangeEnd: (v) {
                player.seek(Duration(milliseconds: v.round()));
                setState(() => _dragging = null);
              },
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(formatDuration(Duration(milliseconds: value.round()))),
                  Text(formatDuration(widget.duration)),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The mini player shares the transport buttons but leaves playback modes here.
class PlaybackControls extends StatelessWidget {
  final bool compact;

  const PlaybackControls({super.key, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    return StreamBuilder<PlaybackState>(
      stream: player.playbackState,
      initialData: player.playbackState.value,
      builder: (context, snap) {
        final s = snap.data;
        final playing = s?.playing ?? false;
        final buffering = s?.processingState == AudioProcessingState.buffering;
        final icon = Icon(playing ? Icons.pause : Icons.play_arrow);
        final toggle = playing ? player.pause : player.play;
        final label = playing ? 'Pause' : 'Play';
        final buttons = [
          IconButton(
            tooltip: 'Previous track',
            iconSize: compact ? 24 : 40,
            icon: const Icon(Icons.skip_previous),
            onPressed: player.skipToPrevious,
          ),
          if (!compact) const SizedBox(width: 16),
          if (buffering)
            compact
                ? const Padding(
                    padding: EdgeInsets.all(12),
                    child: SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                : const SizedBox.square(dimension: 72, child: CircularProgressIndicator())
          else if (compact)
            IconButton(tooltip: label, icon: icon, onPressed: toggle)
          else
            IconButton.filled(tooltip: label, iconSize: 56, icon: icon, onPressed: toggle),
          if (!compact) const SizedBox(width: 16),
          IconButton(
            tooltip: 'Next track',
            iconSize: compact ? 24 : 40,
            icon: const Icon(Icons.skip_next),
            onPressed: player.skipToNext,
          ),
        ];
        if (compact) return Row(mainAxisSize: MainAxisSize.min, children: buttons);
        return ValueListenableBuilder<bool>(
          valueListenable: AppServices.instance.shuffleAndRepeat,
          builder: (context, offered, _) => Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (offered) ...[
                _ModeButton(
                  icon: Icons.shuffle,
                  on: s?.shuffleMode == AudioServiceShuffleMode.all,
                  tooltip: s?.shuffleMode == AudioServiceShuffleMode.all ? 'Shuffle off' : 'Shuffle',
                  onPressed: player.toggleShuffle,
                ),
                const SizedBox(width: 4),
              ],
              ...buttons,
              if (offered) ...[
                const SizedBox(width: 4),
                _ModeButton(
                  icon: s?.repeatMode == AudioServiceRepeatMode.one ? Icons.repeat_one : Icons.repeat,
                  on: (s?.repeatMode ?? AudioServiceRepeatMode.none) != AudioServiceRepeatMode.none,
                  tooltip: switch (s?.repeatMode) {
                    AudioServiceRepeatMode.all => 'Repeat all; tap for repeat one',
                    AudioServiceRepeatMode.one => 'Repeat one; tap for off',
                    _ => 'Repeat',
                  },
                  onPressed: player.cycleRepeat,
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// Shuffle or repeat: in the accent colour while on, faded while off.
class _ModeButton extends StatelessWidget {
  final IconData icon;
  final bool on;
  final String tooltip;
  final VoidCallback onPressed;

  const _ModeButton({required this.icon, required this.on, required this.tooltip, required this.onPressed});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      iconSize: 26,
      tooltip: tooltip,
      isSelected: on,
      color: on ? scheme.primary : scheme.onSurfaceVariant.withValues(alpha: 0.6),
      icon: Icon(icon),
      onPressed: onPressed,
    );
  }
}

/// A network player's volume, kept in step with the side buttons.
class _Volume extends StatefulWidget {
  final RendererOutput output;

  const _Volume({super.key, required this.output});

  @override
  State<_Volume> createState() => _VolumeState();
}

class _VolumeState extends State<_Volume> {
  @override
  void initState() {
    super.initState();
    // It may have been changed from elsewhere since it was last read.
    unawaited(widget.output.readVolume());
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.output.volume,
    builder: (context, volume, _) {
      if (volume == null) return const SizedBox.shrink();
      return Row(
        children: [
          const Icon(Icons.volume_down),
          Expanded(
            child: Slider(
              value: RendererOutput.volumeToSlider(volume),
              onChanged: (v) => widget.output.setVolume(RendererOutput.sliderToVolume(v)),
            ),
          ),
          const Icon(Icons.volume_up),
          SizedBox(width: 32, child: Text('$volume', textAlign: TextAlign.end)),
        ],
      );
    },
  );
}

/// The phone's media volume, kept in step with the side buttons.
class _PhoneVolume extends StatefulWidget {
  const _PhoneVolume();

  @override
  State<_PhoneVolume> createState() => _PhoneVolumeState();
}

class _PhoneVolumeState extends State<_PhoneVolume> {
  double? _volume;
  bool _dragging = false;
  StreamSubscription<double>? _changes;

  @override
  void initState() {
    super.initState();
    SystemVolume.get().then((v) {
      if (mounted && v != null) setState(() => _volume = v);
    });
    _changes = SystemVolume.changes.listen((v) {
      if (mounted && !_dragging) setState(() => _volume = v);
    });
  }

  @override
  void dispose() {
    _changes?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_volume == null) return const SizedBox.shrink();
    return Row(
      children: [
        const Icon(Icons.volume_down),
        Expanded(
          child: Slider(
            value: _volume!.clamp(0, 1),
            onChangeStart: (_) => _dragging = true,
            onChanged: (v) {
              setState(() => _volume = v);
              SystemVolume.set(v);
            },
            onChangeEnd: (v) {
              _dragging = false;
              SystemVolume.set(v);
            },
          ),
        ),
        const Icon(Icons.volume_up),
      ],
    );
  }
}

class _QueuePage extends StatelessWidget {
  const _QueuePage();

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Queue'),
        actions: [
          IconButton(
            tooltip: 'Clear queue',
            icon: const Icon(Icons.clear_all),
            onPressed: () async {
              await player.clearQueue();
              if (context.mounted) Navigator.pop(context);
            },
          ),
        ],
      ),
      body: ValueListenableBuilder<bool>(
        valueListenable: AppServices.instance.trackArtwork,
        builder: (_, showArtwork, _) => StreamBuilder<PlaybackState>(
          stream: player.playbackState,
          initialData: player.playbackState.value,
          builder: (_, state) => TrackStatus.queue(
            state.data,
            builder: (activeIndex) => StreamBuilder<List<MediaItem>>(
              stream: player.queue,
              initialData: player.queue.value,
              builder: (_, snapshot) {
                final items = snapshot.data ?? const [];
                return ReorderableListView.builder(
                  buildDefaultDragHandles: false,
                  itemCount: items.length,
                  onReorderItem: player.moveQueueItem,
                  itemBuilder: (context, i) => _row(context, items[i], i,
                      showArtwork: showArtwork, current: i == state.data?.queueIndex, playing: i == activeIndex),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _row(BuildContext context, MediaItem item, int index,
      {required bool showArtwork, required bool current, required bool playing}) {
    final player = AppServices.instance.player;
    return Dismissible(
      key: ObjectKey(item),
      direction: DismissDirection.endToStart,
      background: Container(
        color: Theme.of(context).colorScheme.errorContainer,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 24),
        child: const Icon(Icons.delete_outline),
      ),
      onDismissed: (_) => player.removeQueueItemAt(index),
      child: TrackTile(
        title: item.title,
        subtitle: item.displaySubtitle ?? item.artist,
        number: index + 1,
        artUri: item.artUri,
        duration: item.duration,
        showArtwork: showArtwork,
        playing: playing,
        // The current entry stays put even while playback is idle.
        action: current
            ? const SizedBox(width: 48)
            : ReorderableDragStartListener(
                index: index,
                child: const Padding(padding: EdgeInsets.all(12), child: Icon(Icons.drag_handle)),
              ),
        onTap: () => player.skipToQueueItem(index),
        onLongPress: () {
          final entries = player.entries;
          if (index < entries.length) {
            showTrackInfo(context, entries[index].item, resource: entries[index].resource);
          }
        },
      ),
    );
  }
}
