import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../boolean_preference.dart';
import '../folder_shortcuts.dart';

/// The menu and the drag handle both use the final position after removal.
Future<void> updateShortcut(ScaffoldMessengerState messenger, FolderShortcuts shortcuts,
    FolderShortcut folder, int? destination, {bool announce = false}) async {
  final index = shortcuts.indexOf(folder.id);
  if (index == destination || (index < 0 && destination == null)) return;
  final next = [...shortcuts.value];
  if (index >= 0) next.removeAt(index);
  if (destination != null) next.insert(destination, folder);
  try {
    await shortcuts.save(next);
    if (messenger.mounted && announce) {
      messenger.showSnackBar(SnackBar(content: Text(index >= 0 ? 'Shortcut removed' : 'Shortcut added')));
    }
  } on Object catch (error) {
    debugPrint('Could not update shortcuts: $error');
    if (messenger.mounted) {
      messenger.showSnackBar(const SnackBar(content: Text('Could not save shortcuts. Please try again.')));
    }
  }
}

/// Folder actions on the device, independent of server playlist permissions.
class ShortcutActions extends StatelessWidget {
  final FolderShortcuts shortcuts;
  final FolderShortcut folder;
  final bool atRoot;
  final bool allowCar;

  static Widget? forFolder(MediaServer server, DidlContainer target,
      {bool atRoot = false, bool phoneOnly = false}) {
    final app = AppServices.instance;
    if (!app.serverShortcuts.value || target.id.isEmpty || target.id == '0') return null;
    final shortcuts = app.folderShortcuts(server);
    final index = shortcuts.indexOf(target.id);
    // Keep the original branch when moving a pin or finding it again in search.
    final restricted = phoneOnly || (index >= 0 && shortcuts.value[index].phoneOnly);
    return ShortcutActions(
      shortcuts: shortcuts,
      folder: (id: target.id, parent: target.parentId, title: target.title, phoneOnly: restricted),
      atRoot: atRoot,
      allowCar: !restricted && FolderShortcuts.carFolder(target),
    );
  }

  const ShortcutActions({super.key, required this.shortcuts, required this.folder, required this.atRoot,
      this.allowCar = false});

  @override
  Widget build(BuildContext context) {
    final list = shortcuts.value;
    final index = shortcuts.indexOf(folder.id);
    final pinned = index >= 0;
    Widget action(IconData icon, String label, int? destination) => ListTile(
      leading: Icon(icon),
      title: Text(label),
      onTap: () async {
        final messenger = ScaffoldMessenger.of(context);
        Navigator.pop(context);
        await updateShortcut(messenger, shortcuts, folder, destination, announce: !atRoot);
      },
    );
    final shown = shortcuts.showInCar(folder.id);
    return Column(mainAxisSize: MainAxisSize.min, children: [
      if (pinned) ...[
        if (atRoot && index > 0) action(Icons.arrow_upward, 'Move shortcut up', index - 1),
        if (atRoot && index < list.length - 1) action(Icons.arrow_downward, 'Move shortcut down', index + 1),
        action(Icons.link_off, 'Remove shortcut', null),
      ] else
        action(Icons.shortcut, 'Add shortcut', list.length),
      if (allowCar)
        ListTile(
          leading: const Icon(Icons.directions_car_outlined),
          title: Text(shown ? 'Hide in car' : 'Show in car'),
          onTap: () async {
            await saveSetting(context, shortcuts.setVisible(folder.id, folder.parent, !shown));
            if (context.mounted) Navigator.pop(context);
          },
        ),
    ]);
  }
}
