import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../pages/browse_page.dart';
import 'library_page_route.dart';
import 'menu_sheet.dart';
import 'rooms_section.dart';

/// Bottom sheet for choosing where audio plays. Switching carries the queue
/// and position over to the new output.
Future<void> showOutputPicker(BuildContext context) =>
    keepListStill(PrimaryScrollController.maybeOf(context), () => _showOutputPicker(context));

Future<void> _showOutputPicker(BuildContext context) async {
  final app = AppServices.instance;
  // The sheet's own context is gone once it closes; questions after the
  // switch are asked from the page that opened it.
  final outer = context;
  await app.registry.refresh();
  if (!context.mounted) return;
  // Speaker switches behind players, read fresh each time the list opens.
  final rooms = RoomsLoader();
  unawaited(rooms.load());
  final ios = defaultTargetPlatform == TargetPlatform.iOS;
  late final airPlayRoute = app.airPlayRoute;
  Future<void>? dismissed;
  await showMenuSheet<void>(
    context,
    builder: (context) => StreamBuilder<void>(
      stream: app.registry.changes,
      builder: (context, _) {
        // The pop result arrives before the sheet has finished sliding away.
        dismissed ??= ModalRoute.of(context)?.completed;
        // Away from home, a player here can't fetch the home library by
        // itself. Said plainly on the row rather than asked about up front:
        // choosing a player is not yet a reason to want this.
        final relayed = app.relay.allowed;
        final away = app.homes.homes.any((h) {
          final s = app.homes.status(h);
          return s.state == HomeState.connected && !s.atHome;
        });
        String? noteFor(MediaRenderer r) {
          final notes = [
            // While the music passes through this phone the renderer can't
            // carry on without it, so that promise is left off.
            if (r.holdsQueue && !relayed) 'Keeps playing the queue on its own',
            if (relayed)
              'Home music passes through this device'
            else if (away)
              'Home music needs this device to pass it on',
          ];
          return notes.isEmpty ? null : notes.join(' · ');
        }

        final options = [
          ('local', 'This device', Icons.smartphone, null, null),
          for (final r in app.registry.renderers) (r.udn, r.name, Icons.speaker, noteFor(r), r),
        ];
        Widget menu() {
          final current = app.player.output;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('Play on'),
              ),
              for (final (id, name, icon, note, renderer) in options) ...[
                ListTile(
                  leading: Icon(icon),
                  title: Text(name),
                  subtitle: note == null ? null : Text(note),
                  trailing: id == current.id ? const Icon(Icons.check) : null,
                  onTap: () async {
                    Navigator.pop(context);
                    final out = app.outputFor(id);
                    if (out != null && outer.mounted) await switchOutputAsking(outer, out);
                  },
                ),
                if (ios && renderer == null && current.isLocal) ...[
                  StreamBuilder<String>(
                    stream: airPlayRoute,
                    builder: (context, snapshot) {
                      final route = snapshot.data ?? '';
                      return ListTile(
                        contentPadding: const EdgeInsetsDirectional.only(start: 56, end: 12),
                        title: const Text('AirPlay'),
                        subtitle: Text(route.isEmpty ? 'Audio from this device' : route),
                        trailing: const SizedBox.square(
                          dimension: 48,
                          child: UiKitView(viewType: 'org.minstrelplayer/airPlay'),
                        ),
                      );
                    },
                  ),
                  if (options.length > 1) const Divider(),
                ],
                if (renderer != null) RoomsSection(loader: rooms, renderer: renderer),
              ],
            ],
          );
        }

        if (!ios) return menu();
        return ListenableBuilder(listenable: app.player.outputListenable, builder: (context, _) => menu());
      },
    ),
  );
  await dismissed;
  rooms.dispose();
}
