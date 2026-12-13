import 'package:flutter/material.dart';

/// Pan text that does not fit, pausing at both ends.
class ScrollingText extends StatelessWidget {
  final String label;
  final TextStyle? style;
  final TextAlign? textAlign;
  final int maxLines;

  const ScrollingText(this.label, {super.key, this.style, this.textAlign, this.maxLines = 1});

  @override
  Widget build(BuildContext context) {
    final text = Text(label, style: style, textAlign: textAlign, maxLines: maxLines, overflow: TextOverflow.ellipsis);
    if (MediaQuery.disableAnimationsOf(context)) return text;
    final effectiveStyle = DefaultTextStyle.of(context).style.merge(style);
    return LayoutBuilder(builder: (context, box) {
      final painter = TextPainter(
        text: TextSpan(text: label, style: effectiveStyle),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: maxLines,
      )..layout(maxWidth: box.maxWidth);
      if (!painter.didExceedMaxLines) {
        painter.dispose();
        return text;
      }
      painter.layout();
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
