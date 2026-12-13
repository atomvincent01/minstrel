import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Pan a single overflowing title, pausing at both ends.
class ScrollingText extends StatelessWidget {
  final String label;
  final TextStyle? style;

  const ScrollingText(this.label, {super.key, this.style});

  @override
  Widget build(BuildContext context) {
    final text = Text(label, style: style, maxLines: 1, overflow: TextOverflow.ellipsis);
    if (MediaQuery.disableAnimationsOf(context)) return text;
    final effectiveStyle = DefaultTextStyle.of(context).style.merge(style);
    return LayoutBuilder(builder: (context, box) {
      final painter = TextPainter(
        text: TextSpan(text: label, style: effectiveStyle),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final overflow = painter.width - box.maxWidth;
      final height = painter.height;
      painter.dispose();
      if (overflow <= 0 || box.maxWidth <= 0) return text;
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
  static const _startPauseMs = 3000;
  static const _endPauseMs = 1000;
  late final _durationMs = _startPauseMs + _endPauseMs + 1000 + (widget.distance * 40).round();
  late final _travel = Interval(_startPauseMs / _durationMs, 1 - _endPauseMs / _durationMs,
      curve: Curves.easeInOut);
  late final _slide = AnimationController(
    vsync: this,
    duration: Duration(milliseconds: _durationMs),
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
        final t = _travel.transform(_slide.value);
        final direction = Directionality.of(context);
        return ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (bounds) {
            // Fade only where text extends past the edge. Keep the first
            // and last letters fully visible during their pauses.
            final fade = math.min(12.0, bounds.width / 2);
            final start = math.min(t * widget.distance, fade) / bounds.width;
            final end = math.min((1 - t) * widget.distance, fade) / bounds.width;
            return LinearGradient(
              begin: AlignmentDirectional.centerStart,
              end: AlignmentDirectional.centerEnd,
              colors: const [Colors.transparent, Colors.white, Colors.white, Colors.transparent],
              stops: [0, start, 1 - end, 1],
            ).createShader(bounds, textDirection: direction);
          },
          child: FittedBox(
            fit: BoxFit.none,
            clipBehavior: Clip.hardEdge,
            alignment: AlignmentDirectional(2 * t - 1, 0),
            child: child,
          ),
        );
      },
    ),
  );
}
