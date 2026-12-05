import 'dart:async';

import 'package:flutter/foundation.dart';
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

/// Playlist management uses the selected container on a direct local connection.
Widget? serverPlaylistMenu(BuildContext context, MediaServer server, DidlContainer playlist) {
  if (!playlist.isWritablePlaylist || !AppServices.instance.serverPlaylists.value ||
      server.homeId != null || server.via != null) {
    return null;
  }
  final directory = server.contentDirectory;
  final actions = isLocalAddress(directory.service.controlUrl.authority).then((local) async {
    if (!local) return const <String>{};
    final advertised = await directory.playlistActions();
    return server.device.isGerbera ? advertised :
        advertised.difference({ContentDirectory.reorderPlaylistAction, ContentDirectory.updatePlaylistAction});
  });
  Future<void> change({required bool rename}) async {
    try {
      if (!await confirmPlaylistChange(context, directory, playlist, rename: rename)) return;
    } on Object catch (e) {
      debugPrint('Could not confirm playlist change: $e');
      if (context.mounted) {
        final message = rename && e is UpnpActionException && e.code == 702
            ? 'The playlist name changed on the server. Refreshing the folder.'
            : 'Could not confirm ${rename ? 'the new name' : 'deletion'}. Refreshing the folder.';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
      }
    }
    server.playlistChanged(playlist.parentId, playlist.id);
  }
  return Column(mainAxisSize: MainAxisSize.min, children: [
    _playlistAction(context, actions,
      supports: (names) => names.contains(ContentDirectory.reorderPlaylistAction) ||
          names.contains(ContentDirectory.updatePlaylistAction) || names.contains(ContentDirectory.deletePlaylistAction),
      icon: Icons.edit_outlined, label: 'Edit playlist',
      open: (names) async {
        final result = await Navigator.push<PlaylistEditResult>(context, MaterialPageRoute(
          builder: (_) => PlaylistEditor(playlist: playlist, directory: directory, actions: names),
        ));
        if (result != null) server.playlistChanged(playlist.parentId, playlist.id);
      }),
    _playlistAction(context, actions,
      supports: (names) => names.contains(ContentDirectory.renamePlaylistAction),
      icon: Icons.drive_file_rename_outline, label: 'Rename playlist…',
      open: (_) => change(rename: true)),
    _playlistAction(context, actions,
      supports: (names) => names.contains(ContentDirectory.deletePlaylistAction),
      icon: Icons.delete_outline, label: 'Delete playlist',
      open: (_) => change(rename: false)),
  ]);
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
  final name = await showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _PlaylistPicker(server: server, track: track),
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

typedef _FolderContents = ({List<DidlContainer> entries, int? nextStart});

class _PlaylistPickerState extends State<_PlaylistPicker> {
  ContentDirectory get _directory => widget.server.contentDirectory;
  final _folders = <String, PlaylistDestination>{};
  final _searches = <String?, StreamSubscription<PlaylistDestination>>{};
  final _failed = <String?>{};
  final _finished = <String?>{};
  LastPlaylistDestination? _remembered;
  PlaylistDestination? _destination;
  Future<_FolderContents>? _listing;
  DidlContainer? _playlist;
  String? _newName;
  String? _error;
  bool _writing = false;

  @override
  void initState() {
    super.initState();
    _remembered = AppServices.instance.lastPlaylistDestination(widget.server);
    _discover(null);
  }

  @override
  void dispose() {
    for (final search in _searches.values) {
      search.cancel();
    }
    super.dispose();
  }

  // Only expand a writable subtree for a selected folder or a remembered path.
  void _discover(PlaylistDestination? parent, {BrowseResult? firstPage}) {
    final id = parent?.folder.id;
    if (_finished.contains(id) || _searches.containsKey(id)) return;
    _failed.remove(id);
    _searches[id] = _directory.playlistDestinations(
      below: id, device: widget.server.device, active: () => mounted, firstPage: firstPage,
    ).listen((found) {
      if (!mounted || _folders.containsKey(found.folder.id)) return;
      final choice = (
        folder: found.folder,
        canCreate: found.canCreate,
        ancestors: [...?parent?.ancestors, if (parent != null) parent.folder, ...found.ancestors],
      );
      setState(() {
        _folders[choice.folder.id] = choice;
        final wanted = _remembered;
        if (wanted == null) return;
        final path = choice.folderPath;
        if (path.length > wanted.path.length || !listEquals(path, wanted.path.sublist(0, path.length))) return;
        if (path.length == wanted.path.length) {
          _listing = _load(choice, restore: wanted);
        } else {
          _discover(choice);
        }
      });
    }, onError: (Object error) {
      debugPrint('Could not find playlist destinations: $error');
      if (mounted) {
        setState(() {
          _searches.remove(id);
          _failed.add(id);
        });
      }
    }, onDone: () {
      if (mounted) {
        setState(() {
          _searches.remove(id);
          _finished.add(id);
        });
      }
    }, cancelOnError: true);
  }

  Future<_FolderContents> _load(PlaylistDestination destination, {
    _FolderContents? previous, LastPlaylistDestination? restore,
  }) async {
    const empty = (entries: <DidlContainer>[], nextStart: null);
    final folderId = destination.folder.id;
    final entries = [...?previous?.entries];
    var start = previous?.nextStart ?? 0;
    while (true) {
      final page = await _directory.browse(folderId, start: start);
      if (!mounted || (restore == null ? _destination != destination : _remembered != restore)) {
        return empty;
      }
      if (start == 0) _discover(destination, firstPage: page);
      for (final entry in page.childContainers(folderId).where((entry) => entry.isWritablePlaylist)) {
        entries.add(entry);
        if (restore != null && entry.id == restore.playlist && entry.title == restore.playlistTitle) {
          _destination = destination;
          _playlist = entry;
          _remembered = null;
        }
      }
      final next = page.nextStart(start);
      if (restore == null || _playlist != null) return (entries: entries, nextStart: next);
      if (next == null) {
        _remembered = null;
        return empty;
      }
      start = next;
    }
  }

  void _reload() {
    _playlist = null;
    _newName = null;
    _listing = _load(_destination!);
  }

  void _open(String? id) {
    _remembered = null;
    final choice = _folders[id];
    if (choice == null || choice == _destination) return;
    setState(() {
      _destination = choice;
      _error = null;
      _reload();
    });
  }

  Future<void> _save() async {
    final playlist = _playlist;
    final name = playlist?.title ?? _newName?.trim();
    if (_writing || name == null || (playlist == null && name.isEmpty)) return;
    setState(() => _writing = true);
    final server = widget.server;
    final trackId = widget.track.id;
    final destination = _destination!;
    final folderId = destination.folder.id;
    String? id = playlist?.id;
    try {
      id ??= await server.contentDirectory.createPlaylist(folderId, name);
      await server.contentDirectory.addToPlaylist(id, trackId);
    } on Object catch (e) {
      debugPrint('Server playlist write failed: $e');
      var detail = '';
      if (playlist == null && id != null) {
        server.playlistChanged(folderId, id);
        detail = 'Created “$name”. ';
      }
      if (!mounted) return;
      // A lost response can follow a successful write. Require a fresh choice.
      setState(() {
        _error = '${detail}Could not finish saving. Check the playlist before retrying.';
        _writing = false;
        _reload();
      });
      return;
    }
    server.playlistChanged(folderId, id);
    await AppServices.instance.rememberPlaylistDestination(server, destination, id, name);
    if (mounted) Navigator.pop(context, name);
  }

  Widget _folderField() {
    final names = <String, int>{};
    for (final choice in _folders.values) {
      names.update(choice.folder.title, (n) => n + 1, ifAbsent: () => 1);
    }
    final choices = [
      for (final choice in _folders.values)
        (
          id: choice.folder.id,
          label: [
            for (final ancestor in choice.ancestors)
              if (_folders.containsKey(ancestor.id) || names[choice.folder.title]! > 1) ancestor.title,
            choice.folder.title,
          ].join(' / '),
        ),
    ]..sort((a, b) => a.label.compareTo(b.label));
    final selected = _destination?.folder.id;
    final hasChildren = _folders.values.any((choice) => choice.ancestors.any((folder) => folder.id == selected));
    return DropdownButtonFormField<String>(
      initialValue: selected,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: 'Destination folder', border: const OutlineInputBorder(),
        helperText: hasChildren ? 'Open the folder list to choose a subfolder.' : null, helperMaxLines: 2,
      ),
      hint: const Text('Select a folder'),
      items: [
        for (final choice in choices)
          DropdownMenuItem(value: choice.id, child: Tooltip(message: choice.label, child: Text(
            choice.label, maxLines: 1, overflow: TextOverflow.ellipsis,
          ))),
      ],
      onChanged: _writing || choices.isEmpty ? null : _open,
      onTap: () => _remembered = null,
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_writing,
    child: FutureBuilder<_FolderContents>(
      future: _listing,
      builder: (context, snapshot) {
        final contents = snapshot.connectionState == ConnectionState.done ? snapshot.data : null;
        final playlists = contents?.entries ?? const <DidlContainer>[];
        final destination = _destination;
        final loading = _listing != null && snapshot.connectionState == ConnectionState.waiting;
        final canCreate = destination?.canCreate == true;
        final canSave = !_writing && contents != null &&
            (_playlist != null || (canCreate && (_newName?.trim().isNotEmpty ?? false)));
        return AlertDialog(
          scrollable: true,
          insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
          title: const Text('Add to server playlist'),
          content: SizedBox(
            width: 420,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(widget.track.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 16),
                _folderField(),
                if (_searches.isNotEmpty) const LinearProgressIndicator(),
                if (_failed.isNotEmpty) ...[
                  const Text('Could not load all destination folders.'),
                  TextButton(onPressed: _writing ? null : () => setState(() {
                    for (final id in _failed.toList()) {
                      _discover(_folders[id]);
                    }
                  }), child: const Text('Retry folders')),
                ] else if (_folders.isEmpty && _searches.isEmpty)
                  const Text('No writable destination folders.'),
                const SizedBox(height: 12),
                if (_writing || loading)
                  const LinearProgressIndicator()
                else if (snapshot.hasError && destination != null) ...[
                  const Text('Could not load this folder.'),
                  TextButton(
                    onPressed: () => setState(_reload),
                    child: const Text('Retry'),
                  ),
                ] else ...[
                  Row(children: [
                    Expanded(
                      child: DropdownButtonFormField<DidlContainer>(
                        initialValue: _playlist,
                        isExpanded: true,
                        decoration: const InputDecoration(labelText: 'Playlist', border: OutlineInputBorder()),
                        hint: Text(destination != null && playlists.isEmpty ? 'No writable playlists here' : 'Select a playlist',
                            overflow: TextOverflow.ellipsis),
                        items: [
                          for (final playlist in playlists)
                            DropdownMenuItem(value: playlist, child: Text(playlist.title, overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: playlists.isEmpty ? null : (value) => setState(() {
                          _playlist = value;
                          _newName = null;
                        }),
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: contents != null && canCreate && _newName == null ? () => setState(() {
                        _playlist = null;
                        _newName = '';
                      }) : null,
                      child: const Text('New'),
                    ),
                  ]),
                  if (destination != null && !canCreate)
                    const Text('Choose an existing playlist in this folder.'),
                  if (_newName != null) ...[
                    const SizedBox(height: 12),
                    TextFormField(
                      initialValue: _newName,
                      autofocus: true,
                      decoration: const InputDecoration(labelText: 'Playlist name', border: OutlineInputBorder()),
                      onChanged: (value) => setState(() => _newName = value),
                    ),
                  ],
                  if (contents?.nextStart != null && destination != null)
                    TextButton(
                      onPressed: () => setState(() {
                        _listing = _load(destination, previous: contents);
                      }),
                      child: const Text('Load more'),
                    ),
                ],
                if (snapshot.hasError && destination == null)
                  const Text('Could not confirm the previous playlist. Choose a destination folder.'),
                if (_error case final error?) ...[
                  const SizedBox(height: 12),
                  Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: _writing ? null : () => Navigator.pop(context), child: const Text('Cancel')),
            FilledButton(onPressed: canSave ? _save : null, child: Text(_newName == null ? 'Add' : 'Create and add')),
          ],
        );
      },
    ),
  );
}
