import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';

import '../app_services.dart';
import '../pages/now_playing_page.dart';
import 'cover_art.dart';

/// Compact player shown under every page while something is queued.
class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    return StreamBuilder<MediaItem?>(
      stream: player.mediaItem,
      builder: (context, snap) {
        final item = snap.data;
        if (item == null) return const SizedBox.shrink();
        final credits = (item.displaySubtitle ?? item.artist)?.trim();
        final album = item.album?.trim();
        final text = Theme.of(context).textTheme;
        return Material(
          color: Theme.of(context).colorScheme.surfaceContainer,
          child: SafeArea(
            top: false,
            child: InkWell(
              key: const ValueKey('mini-player'),
              onTap: () => Navigator.push(
                  context, MaterialPageRoute<void>(builder: (_) => const NowPlayingPage())),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  StreamBuilder<Duration>(
                    stream: player.positions,
                    builder: (context, s) {
                      final pos = s.data ?? Duration.zero;
                      final dur = item.duration;
                      final v = dur == null || dur.inMilliseconds == 0
                          ? 0.0
                          : (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0);
                      return LinearProgressIndicator(value: v, minHeight: 2);
                    },
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: LayoutBuilder(builder: (context, constraints) {
                      final details = Row(
                        children: [
                          CoverArt(item.artUri, size: 48),
                          const SizedBox(width: 12),
                          Expanded(
                            child: DefaultTextStyle.merge(
                              style: text.bodySmall,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(item.title, style: text.bodyMedium),
                                  if (credits != null && credits.isNotEmpty) Text(credits),
                                  if (album != null && album.isNotEmpty) Text(album),
                                ],
                              ),
                            ),
                          ),
                        ],
                      );
                      final output = ListenableBuilder(
                        listenable: player.outputListenable,
                        builder: (context, _) => Text('on ${player.output.name}',
                            maxLines: 2, overflow: TextOverflow.ellipsis, style: text.bodySmall),
                      );
                      const controls = PlaybackControls(compact: true);
                      if (constraints.maxWidth < 480) {
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            details,
                            Row(children: [Expanded(child: output), controls]),
                          ],
                        );
                      }
                      return Row(children: [
                        Expanded(child: details),
                        const SizedBox(width: 12),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: constraints.maxWidth / 3),
                          child: output,
                        ),
                        controls,
                      ]);
                    }),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
