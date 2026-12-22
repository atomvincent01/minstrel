import 'package:flutter/material.dart';

import '../app_services.dart';
import 'output_picker.dart';
import 'scrolling_text.dart';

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
            label: out.isLocal || MediaQuery.disableAnimationsOf(context)
                ? Text(out.name, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis)
                : ScrollingText(out.name),
          ),
        );
      },
    );
  }
}

/// Keep the output, volume and queue captions aligned in the mini player.
class PlayerShortcut extends StatelessWidget {
  final Icon icon;
  final Widget label;
  final VoidCallback? onPressed;

  const PlayerShortcut({super.key, required this.icon, required this.label, required this.onPressed});

  @override
  Widget build(BuildContext context) => TextButton(
    // Let the mini player set the vertical spacing, even for a two-line name.
    style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12)),
    onPressed: onPressed,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        icon,
        DefaultTextStyle(
          style: Theme.of(context).textTheme.labelSmall!.copyWith(
            color: onPressed == null ? Theme.of(context).disabledColor : null,
          ),
          child: label,
        ),
      ],
    ),
  );
}
