import 'package:flutter/material.dart';

import '../app_services.dart';
import 'output_picker.dart';

/// Opens the output picker from the app bar or the mini player.
class OutputButton extends StatelessWidget {
  final bool showName;

  const OutputButton({super.key, this.showName = false});

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    final waiting = AppServices.instance.rendererRecovery.waiting;
    return ListenableBuilder(
      listenable: Listenable.merge([player.outputListenable, waiting]),
      builder: (context, _) {
        if (waiting.value case final name?) {
          return IconButton(
            tooltip: 'Waiting for $name',
            icon: const Icon(Icons.hourglass_empty),
            onPressed: () => showOutputPicker(context),
          );
        }
        final out = player.output;
        final icon = Icon(out.isLocal ? Icons.smartphone : Icons.speaker);
        final tooltip = 'Play on: ${out.name}';
        final color = out.isLocal ? null : Theme.of(context).colorScheme.primary;
        void pick() => showOutputPicker(context);
        if (!showName) return IconButton(tooltip: tooltip, icon: icon, color: color, onPressed: pick);
        return Tooltip(
          message: tooltip,
          child: PlayerShortcut(
            onPressed: pick,
            icon: icon,
            label: _OutputName(out.name, local: out.isLocal),
          ),
        );
      },
    );
  }
}

/// Keep the output, queue and volume captions aligned in the mini player.
class PlayerShortcut extends StatelessWidget {
  final Icon icon;
  final Widget label;
  final VoidCallback onPressed;

  const PlayerShortcut({super.key, required this.icon, required this.label, required this.onPressed});

  @override
  Widget build(BuildContext context) => TextButton(
    // Let the mini player set the vertical spacing, even for a two-line name.
    style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12)),
    onPressed: onPressed,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [icon, DefaultTextStyle(style: Theme.of(context).textTheme.labelSmall!, child: label)],
    ),
  );
}

/// Pan just the overflowing part of the name, pausing at both ends.
class _OutputName extends StatelessWidget {
  final String label;
  final bool local;

  const _OutputName(this.label, {required this.local});

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style;
    final fixed = local || MediaQuery.disableAnimationsOf(context);
    final text = Text(label, style: style, textAlign: TextAlign.center, maxLines: fixed ? 2 : 1,
        overflow: TextOverflow.ellipsis);
    if (fixed) return text;
    return LayoutBuilder(builder: (context, box) {
      final painter = TextPainter(
        text: TextSpan(text: label, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final overflow = painter.width - box.maxWidth;
      final height = painter.height;
      painter.dispose();
      if (overflow <= 0) return text;
      return SizedBox(
        height: height,
        width: box.maxWidth,
        child: _Marquee(key: ValueKey((label, overflow)), distance: overflow, child: text),
      );
    });
  }
}

class _Marquee extends StatefulWidget {
  final double distance;
  final Widget child;

  const _Marquee({super.key, required this.distance, required this.child});

  @override
  State<_Marquee> createState() => _MarqueeState();
}

class _MarqueeState extends State<_Marquee> with SingleTickerProviderStateMixin {
  late final _slide = AnimationController(
    vsync: this,
    duration: Duration(milliseconds: 2200 + (widget.distance * 40).round()),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _slide.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: AnimatedBuilder(
      animation: _slide,
      child: widget.child,
      builder: (context, child) {
        final t = const Interval(0.2, 0.8, curve: Curves.easeInOut).transform(_slide.value);
        return FittedBox(
          fit: BoxFit.none,
          clipBehavior: Clip.hardEdge,
          alignment: AlignmentDirectional(2 * t - 1, 0),
          child: child,
        );
      },
    ),
  );
}
