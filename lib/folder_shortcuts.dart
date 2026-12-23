import 'package:flutter/material.dart' show IconData, Icons, ValueNotifier;
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Keep navigation targets on this device. Artwork URLs and playlist write
/// permissions come from the selected server on the current connection.
typedef FolderShortcut = ({String id, String parent, String title, bool phoneOnly});

class FolderShortcuts extends ValueNotifier<List<FolderShortcut>> {
  final SharedPreferences _prefs;
  final String _key;
  FolderShortcuts? _local;
  void Function(String parent)? onCarChange;

  FolderShortcuts(this._prefs, this._key, {FolderShortcuts? local})
      : _local = local,
        super(local?.value ?? _read(_prefs, _key)) {
    local?.addListener(_followLocal);
  }

  void connectCar(void Function(String parent) changed) {
    // Both routes have the same car folder IDs. Subscribe only once.
    onCarChange ??= changed;
    _local?.onCarChange ??= changed;
  }

  void _followLocal() {
    final local = _local;
    if (local != null && !_prefs.containsKey(_key)) value = local.value;
  }

  void _detachLocal() {
    _local?.removeListener(_followLocal);
    _local = null;
  }

  @override
  void dispose() {
    _detachLocal();
    super.dispose();
  }

  static List<FolderShortcut> _read(SharedPreferences prefs, String key) {
    final stored = prefs.get(key);
    if (stored is! List || stored.any((part) => part is! String)) return const [];
    final parts = stored.cast<String>();
    // Earlier builds stored triples. An empty ID cannot be a shortcut,
    // so it can mark the format that also remembers a non-audio ancestor.
    final extended = parts.firstOrNull == '';
    final width = extended ? 4 : 3;
    final seen = {'', '0'};
    return List.unmodifiable([
      for (var i = extended ? 1 : 0; i + width <= parts.length; i += width)
        if (seen.add(parts[i]))
          (id: parts[i], parent: parts[i + 1], title: parts[i + 2], phoneOnly: extended && parts[i + 3] == '1'),
    ]);
  }

  int indexOf(String id) => value.indexWhere((s) => s.id == id);

  String _carKey(String id) => '$_key.car.${Uri.encodeComponent(id)}';

  /// Follow the server object across renames, shortcuts and ordinary rows.
  /// Read from the preferences cache without keeping a notifier per album.
  bool showInCar(String id) => _prefs.getBool(_carKey(id)) ?? _local?.showInCar(id) ?? true;

  List<FolderShortcut> get inCar => [
    for (final link in value)
      if (!link.phoneOnly && showInCar(link.id)) link,
  ];

  static bool _visual(String type) {
    final cls = type.toLowerCase();
    return cls.contains('photo') || cls.contains('video') || cls.contains('picture') || cls.contains('image');
  }

  static bool audioFolder(DidlContainer folder) => !_visual(folder.upnpClass);

  /// Some servers, including Gerbera, use a generic container for the video tree.
  /// Only use names as a last resort, never for a music album, artist or playlist.
  static bool carFolder(DidlContainer folder) {
    if (!audioFolder(folder)) return false;
    if (folder.rawXml.contains('contentClass')) {
      final classes = folder.otherTags.where((tag) => tag.name == 'contentClass');
      if (classes.isNotEmpty) return classes.any((tag) => !_visual(tag.value));
    }
    if (folder.upnpClass != 'object.container' && folder.upnpClass != DidlContainer.folderClass) return true;
    return !const {'video', 'videos', 'all video', 'all videos'}.contains(folder.title.trim().toLowerCase());
  }

  bool visible(DidlContainer folder) => carFolder(folder) && showInCar(folder.id);

  Future<void> setVisible(String id, String parent, bool visible) async {
    if (!await _prefs.setBool(_carKey(id), visible)) throw Exception('Could not save folder visibility');
    notifyListeners();
    onCarChange?.call(parent);
    if (parent != '0' && indexOf(id) >= 0) onCarChange?.call('0');
  }

  Future<void> save(List<FolderShortcut> next) async {
    // Keep the drop position visible while the platform saves the order.
    final before = value;
    final pending = List<FolderShortcut>.unmodifiable(next);
    value = pending;
    try {
      final saved = await _prefs.setStringList(_key, [
        '',
        for (final s in pending) ...[s.id, s.parent, s.title, s.phoneOnly ? '1' : '0'],
      ]);
      if (!saved) throw StateError('Could not save folder shortcuts');
      // Saving even an empty list gives this home its own preferences.
      _detachLocal();
    } catch (_) {
      if (identical(value, pending)) value = before;
      rethrow;
    }
    onCarChange?.call('0');
  }

  static IconData placeholder(DidlContainer folder) => folder.isPlaylist ? Icons.queue_music : Icons.folder;

  /// A server can reuse a container ID under a different parent after a rebuild.
  static bool _matches(FolderShortcut link, DidlContainer folder) =>
      link.id == folder.id && (link.parent.isEmpty || folder.parentId == link.parent);

  /// Promote existing root folders without loading them or listing them twice.
  static Map<String, DidlContainer> promoted(List<FolderShortcut> links, Iterable<DidlObject> rows) {
    if (links.isEmpty) return const {};
    final byId = {for (final link in links) link.id: link};
    final direct = <String, DidlContainer>{};
    for (final folder in rows.whereType<DidlContainer>()) {
      final link = byId[folder.id];
      if (link != null && _matches(link, folder)) direct[folder.id] = folder;
    }
    return direct;
  }

  static Future<DidlContainer?> resolve(FolderShortcut link, ContentDirectory directory) async {
    final target = await directory.metadata(link.id);
    return target is DidlContainer && _matches(link, target) ? target : null;
  }
}
