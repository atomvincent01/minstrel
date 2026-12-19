import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Keep navigation targets on this device. Artwork URLs and playlist write
/// permissions come from the selected server on the current connection.
typedef FolderShortcut = ({String id, String parent, String title});

class FolderShortcuts extends ValueNotifier<List<FolderShortcut>> {
  final SharedPreferences _prefs;
  final String _key;

  FolderShortcuts(this._prefs, this._key) : super(_read(_prefs, _key));

  static List<FolderShortcut> _read(SharedPreferences prefs, String key) {
    final stored = prefs.get(key);
    if (stored is! List || stored.any((part) => part is! String)) return const [];
    final parts = stored.cast<String>();
    final seen = {'', '0'};
    return List.unmodifiable([
      for (var i = 0; i + 2 < parts.length; i += 3)
        if (seen.add(parts[i])) (id: parts[i], parent: parts[i + 1], title: parts[i + 2]),
    ]);
  }

  int indexOf(String id) => value.indexWhere((s) => s.id == id);

  Future<void> save(List<FolderShortcut> next) async {
    final saved = await _prefs.setStringList(_key, [
      for (final s in next) ...[s.id, s.parent, s.title],
    ]);
    if (!saved) throw StateError('Could not save folder shortcuts');
    value = List.unmodifiable(next);
  }

  /// A server can reuse a container ID under a different parent after a rebuild.
  static bool matches(FolderShortcut link, DidlContainer folder) =>
      link.id == folder.id && (link.parent.isEmpty || folder.parentId == link.parent);
}
