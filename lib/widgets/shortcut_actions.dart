import 'package:flutter/material.dart';

import '../folder_shortcuts.dart';

/// Folder actions on the device, independent of server playlist permissions.
class ShortcutActions extends StatelessWidget {
  final FolderShortcuts shortcuts;
  final FolderShortcut folder;
  final bool atRoot;

  const ShortcutActions({super.key, required this.shortcuts, required this.folder, required this.atRoot});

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
        final next = [...list];
        if (pinned) next.removeAt(index);
        if (destination != null) next.insert(destination, folder);
        try {
          await shortcuts.save(next);
          if (messenger.mounted && !atRoot) {
            messenger.showSnackBar(SnackBar(content: Text(pinned ? 'Shortcut removed' : 'Shortcut added')));
          }
        } on Object catch (error) {
          debugPrint('Could not update shortcuts: $error');
          if (messenger.mounted) {
            messenger.showSnackBar(const SnackBar(content: Text('Could not save shortcuts. Please try again.')));
          }
        }
      },
    );
    if (!pinned) return action(Icons.shortcut, 'Add shortcut', list.length);
    return Column(mainAxisSize: MainAxisSize.min, children: [
      if (atRoot && index > 0) action(Icons.arrow_upward, 'Move shortcut up', index - 1),
      if (atRoot && index < list.length - 1) action(Icons.arrow_downward, 'Move shortcut down', index + 1),
      action(Icons.link_off, 'Remove shortcut', null),
    ]);
  }
}
