import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../playback/renderer_output.dart';
import 'menu_sheet.dart';

/// The EQ for Minstrel's music, even when the WiiM has switched inputs.
class WiiMEqualizer extends StatefulWidget {
  final RendererOutput output;
  final bool lastPlayed;

  const WiiMEqualizer({super.key, required this.output, required this.lastPlayed});

  @override
  State<WiiMEqualizer> createState() => _WiiMEqualizerState();
}

class _WiiMEqualizerState extends State<WiiMEqualizer> {
  bool _saving = false;

  String _name(WiiMEq eq) => eq.kind == WiiMEqKind.off ? 'Off' : eq.name;

  Future<void> _choose() async {
    final output = widget.output;
    late final presets = output.eqPresets();
    final choice = await showMenuSheet<WiiMEq>(
      context,
      builder: (context) => FutureBuilder(
        future: presets,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()));
          }
          final options = snapshot.data;
          if (!mounted || options == null || options.isEmpty) {
            return const Padding(padding: EdgeInsets.all(24), child: Text('Could not load EQ presets.'));
          }
          return ValueListenableBuilder(
            valueListenable: output.musicEq,
            builder: (context, current, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final kind in [WiiMEqKind.off, WiiMEqKind.graphic, WiiMEqKind.parametric]) ...[
                  if (kind != WiiMEqKind.off && options.any((eq) => eq.kind == kind))
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(kind == WiiMEqKind.graphic ? 'Graphic EQ' : 'Parametric EQ',
                          style: Theme.of(context).textTheme.titleSmall),
                    ),
                  for (final eq in options.where((eq) => eq.kind == kind))
                    ListTile(
                      title: Text(_name(eq)),
                      trailing: current == eq ? const Icon(Icons.check) : null,
                      enabled: current != null && output.canSelectEq,
                      onTap: () => Navigator.pop(context, eq),
                    ),
                ],
              ],
            ),
          );
        },
      ),
    );
    // The input or player may have changed while the sheet was open.
    if (!mounted || choice == null || widget.lastPlayed || !output.canSelectEq) return;
    final current = output.musicEq.value;
    if (current == null || choice == current) return;
    setState(() => _saving = true);
    try {
      if (await output.selectEq(choice)) return;
    } on Exception {
      // Keep the last confirmed name if the renderer cannot apply the preset.
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not change EQ preset.')));
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: widget.output.musicEq,
        builder: (context, eq, _) {
          if (eq == null || widget.output.renderer.strategy != QueueStrategy.wiim) return const SizedBox.shrink();
          if (widget.lastPlayed) {
            return Text(
              'Saved EQ · ${_name(eq)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelLarge,
            );
          }
          return ActionChip(
            avatar: const Icon(Icons.equalizer, size: 18),
            label: Text('EQ · ${_name(eq)}', maxLines: 1, overflow: TextOverflow.ellipsis),
            tooltip: 'Choose EQ preset',
            onPressed: _saving ? null : _choose,
          );
        },
      );
}
