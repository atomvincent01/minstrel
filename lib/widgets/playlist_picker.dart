import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../pages/playlist_editor.dart';

/// A menu entry for a track that can be referenced on its originating server.
Widget? serverPlaylistAction(BuildContext context, DidlItem? track) {
  final udn = track?.serverUdn;
  if (track == null || !track.isAudio || track.id.isEmpty || udn == null) return null;
  final app = AppServices.instance;
  if (!app.serverPlaylists.value) return null;
  final server = app.registry.server(udn);
  if (server == null) return null;
  return _playlistAction(context, server.contentDirectory.playlistActions(),
      supports: (actions) => actions.contains(ContentDirectory.createReferenceAction),
      icon: Icons.playlist_add_outlined, label: 'Add to server playlist',
      open: (_) => showPlaylistPicker(context, server, track));
}

/// The folder's More menu edits this specific playlist from a direct local connection.
Widget? editServerPlaylistAction(BuildContext context, MediaServer server, DidlContainer playlist,
    VoidCallback onDeleted) {
  if (!playlist.isWritablePlaylist || !AppServices.instance.serverPlaylists.value ||
      server.homeId != null || server.via != null) {
    return null;
  }
  final directory = server.contentDirectory;
  final actions = isLocalAddress(directory.service.controlUrl.authority)
      .then<Set<String>>((local) => local ? directory.playlistActions() : const <String>{});
  return _playlistAction(context, actions,
      supports: (names) => names.contains(ContentDirectory.reorderPlaylistAction) ||
          names.contains(ContentDirectory.deletePlaylistAction),
      icon: Icons.edit_outlined, label: 'Edit server playlist',
      open: (names) async {
        final result = await Navigator.push<PlaylistEditResult>(context, MaterialPageRoute(
          builder: (_) => PlaylistEditor(playlist: playlist, directory: directory, actions: names),
        ));
        if (context.mounted && result == PlaylistEditResult.deleted) onDeleted();
      });
}

Widget _playlistAction(BuildContext context, Future<Set<String>> actions, {
  required bool Function(Set<String>) supports,
  required IconData icon,
  required String label,
  required void Function(Set<String>) open,
}) =>
    FutureBuilder<Set<String>>(
    future: actions,
    builder: (sheet, snapshot) {
      final names = snapshot.data;
      if (names == null || !supports(names)) return const SizedBox.shrink();
      return ListTile(
        leading: Icon(icon),
        title: Text(label),
        onTap: () {
          Navigator.pop(sheet);
          if (context.mounted && AppServices.instance.serverPlaylists.value) open(names);
        },
      );
    },
  );

/// Pick a destination on the server that supplied the playing track.
Future<void> showPlaylistPicker(BuildContext context, MediaServer server, DidlItem track) async {
  final name = await Navigator.of(context).push<String>(
    MaterialPageRoute(
      builder: (_) => _PlaylistPicker(server: server, track: track),
    ),
  );
  if (name != null && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Added “${track.title}” to “$name”')));
  }
}

class _PlaylistPicker extends StatefulWidget {
  final MediaServer server;
  final DidlItem track;
  const _PlaylistPicker({required this.server, required this.track});

  @override
  State<_PlaylistPicker> createState() => _PlaylistPickerState();
}

typedef _FolderContents = ({bool canCreate, List<DidlContainer> entries, int? nextStart});

class _PlaylistPickerState extends State<_PlaylistPicker> {
  ContentDirectory get _directory => widget.server.contentDirectory;
  final _path = <DidlContainer>[];
  late final _actions = _directory.playlistActions();
  late Future<_FolderContents> _listing = _load();
  bool _writing = false;

  Future<_FolderContents> _load([_FolderContents? previous]) async {
    final current = _path.lastOrNull;
    final ancestors = {'0', ..._path.map((f) => f.id)};
    final actions = await _actions;
    if (!actions.contains(ContentDirectory.createReferenceAction)) {
      throw UnsupportedError('This server does not support adding tracks to playlists.');
    }
    final folder = previous == null && actions.contains('CreateObject')
        ? current ?? await _directory.metadata('0')
        : null;
    final start = previous?.nextStart ?? 0;
    final page = await _directory.browse(current?.id ?? '0', start: start);
    return (
      entries: [
        ...?previous?.entries,
        for (final entry in page.objects.whereType<DidlContainer>())
          if (!ancestors.contains(entry.id) && (!entry.isPlaylist || entry.isWritablePlaylist)) entry,
      ],
      canCreate: previous?.canCreate ?? (folder is DidlContainer && folder.canCreatePlaylist),
      nextStart: page.nextStart(start),
    );
  }

  void _open(DidlContainer? folder) {
    setState(() {
      if (folder == null) {
        _path.removeLast();
      } else {
        _path.add(folder);
      }
      _listing = _load();
    });
  }

  Future<void> _save({DidlContainer? playlist}) async {
    if (_writing) return;
    String? name = playlist?.title;
    if (playlist == null) {
      var input = '';
      name = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('New playlist'),
          content: TextField(
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Playlist name'),
            onChanged: (text) => input = text.trim(),
            onSubmitted: (text) {
              if (text.trim().isNotEmpty) Navigator.pop(context, text.trim());
            },
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
            TextButton(
              onPressed: () {
                if (input.isNotEmpty) Navigator.pop(context, input);
              },
              child: const Text('Create and add'),
            ),
          ],
        ),
      );
      if (name == null || !mounted) return;
    }
    setState(() => _writing = true);
    String? id = playlist?.id;
    try {
      id ??= await _directory.createPlaylist(_path.lastOrNull?.id ?? '0', name!);
      await _directory.addToPlaylist(id, widget.track.id);
      if (mounted) Navigator.pop(context, name);
    } on Object catch (e) {
      if (!mounted) return;
      debugPrint('Server playlist write failed: $e');
      // A lost response can follow a successful write. Never replay it automatically.
      final detail = playlist == null && id != null ? 'Created “$name”. ' : '';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('${detail}Could not finish saving. Check the playlist before retrying.')));
      setState(() {
        _writing = false;
        _listing = _load();
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_writing,
    child: Scaffold(
      appBar: AppBar(title: const Text('Add to server playlist')),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            leading: _path.isEmpty
                ? const Icon(Icons.dns_outlined)
                : IconButton(
                    tooltip: 'Parent folder',
                    icon: const Icon(Icons.arrow_upward),
                    onPressed: _writing ? null : () => _open(null),
                  ),
            title: Text([widget.server.name, ..._path.map((f) => f.title)].join(' / ')),
            subtitle: Text(widget.track.title),
          ),
          Expanded(
            child: FutureBuilder<_FolderContents>(
              future: _listing,
              builder: (context, snapshot) {
                if (_writing || snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) return const Center(child: Text('Could not load this folder.'));
                final contents = snapshot.requireData;
                final (:entries, :canCreate, :nextStart) = contents;
                if (entries.isEmpty && !canCreate && nextStart == null) {
                  return const Center(child: Text('No writable playlists here'));
                }
                return ListView.builder(
                  itemCount: entries.length + (canCreate ? 1 : 0) + (nextStart == null ? 0 : 1),
                  itemBuilder: (context, index) {
                    if (canCreate && index == 0) {
                      return ListTile(
                        leading: const Icon(Icons.playlist_add),
                        title: const Text('New playlist here'),
                        onTap: () => _save(),
                      );
                    }
                    final entryIndex = index - (canCreate ? 1 : 0);
                    if (entryIndex == entries.length) {
                      return ListTile(
                        title: const Text('Load more'),
                        onTap: () => setState(() {
                          _listing = _load(contents);
                        }),
                      );
                    }
                    final entry = entries[entryIndex];
                    return ListTile(
                      title: Text(entry.title),
                      leading: Icon(entry.isWritablePlaylist ? Icons.playlist_add : Icons.folder_outlined),
                      trailing: entry.isWritablePlaylist ? null : const Icon(Icons.chevron_right),
                      onTap: () => entry.isWritablePlaylist ? _save(playlist: entry) : _open(entry),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}
