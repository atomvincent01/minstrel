import 'dart:async';

import 'package:flutter/material.dart';

import '../cache/artwork_cache.dart';

/// Album art from a media server, with a placeholder while loading or when
/// the server has none.
class CoverArt extends StatefulWidget {
  final Uri? uri;
  final double size;
  final IconData placeholder;

  const CoverArt(this.uri,
      {super.key, this.size = 48, this.placeholder = Icons.music_note});

  const CoverArt.track(Uri? uri, {Key? key, required bool hasSubtitle})
      : this(uri, key: key, size: hasSubtitle ? 44 : 32);

  @override
  State<CoverArt> createState() => _CoverArtState();
}

class _CoverArtState extends State<CoverArt> {
  late final StreamSubscription<Uri> _changes;
  static const _delays = [Duration(milliseconds: 500), Duration(seconds: 2)];
  int _retries = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _changes = artworkCache.changes.listen((uri) {
      if (uri == widget.uri?.removeFragment()) setState(() {});
    });
  }

  @override
  void didUpdateWidget(CoverArt oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.uri != oldWidget.uri) {
      _timer?.cancel();
      _timer = null;
      _retries = 0;
    }
  }

  @override
  void dispose() {
    _changes.cancel();
    _timer?.cancel();
    super.dispose();
  }

  void _retryAfter(Object error) {
    if (_timer != null || _retries >= _delays.length) return;
    final temporary = switch (error) {
      NetworkImageLoadException(:final statusCode) =>
        statusCode == 408 || statusCode == 429 || (statusCode >= 500 && statusCode < 600),
      _ => isArtworkConnectionError(error) || error is TimeoutException,
    };
    if (temporary) {
      _timer = Timer(_delays[_retries], () {
        _timer = null;
        setState(() => _retries++);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    final uri = widget.uri;
    final scheme = Theme.of(context).colorScheme;
    final fallback = Container(
      width: size,
      height: size,
      color: scheme.surfaceContainerHighest,
      child: Icon(widget.placeholder, size: size * 0.5, color: scheme.onSurfaceVariant),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(size > 100 ? 12 : 4),
      child: uri == null
          ? fallback
          : Image(
              image: ResizeImage.resizeIfNeeded(
                (size * MediaQuery.devicePixelRatioOf(context)).round(),
                null,
                ExactAssetImage(artworkCache.imageKey(uri), bundle: artworkCache),
              ),
              key: ValueKey(_retries),
              width: size,
              height: size,
              fit: BoxFit.cover,
              errorBuilder: (_, error, _) {
                _retryAfter(error);
                return fallback;
              },
              frameBuilder: (_, child, frame, sync) =>
                  sync || frame != null ? child : fallback,
            ),
    );
  }
}

String formatDuration(Duration? d) {
  if (d == null) return '';
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$s' : '$m:$s';
}
