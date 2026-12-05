import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../pages/playlist_editor.dart';

bool _canReference(DidlItem track, MediaServer server) =>
    track.serverUdn == server.udn && track.id.isNotEmpty && track.isAudio;

bool _supportsAppend(Set<String> actions) => actions.contains(ContentDirectory.createReferenceAction);

/// A menu entry for a track that can be referenced on its originating server.
Widget? serverPlaylistAction(BuildContext context, DidlItem? track) {
  final udn = track?.serverUdn;
  if (track == null || udn == null) return null;
  final app = AppServices.instance;
  if (!app.serverPlaylists.value) return null;
  final server = app.registry.server(udn);
  if (server == null || !_canReference(track, server)) return null;
  return _playlistAction(context, server.contentDirectory.playlistActions(),
      supports: _supportsAppend,
      icon: Icons.playlist_add_outlined, label: 'Add to server playlist',
      open: (_) => showPlaylistPicker(context, server, track));
}

/// Manage a writable playlist locally or through its paired Subsonic bridge.
Widget? serverPlaylistMenu(BuildContext context, MediaServer server, DidlContainer playlist) {
  if (!playlist.isWritablePlaylist || !AppServices.instance.serverPlaylists.value) return null;
  final directory = server.contentDirectory;
  final home = server.homeId;
  final paired = home != null || server.via != null;
  if (paired) {
    // Favorites also accepts track references, but is not a user playlist.
    if (!server.device.isSubsonicBridge || home == null || server.via == null ||
        !playlist.id.startsWith('playlist/')) {
      return null;
    }
    final location = server.device.location;
    bool throughHome(Uri url) => HomeProxy.isHomeUrl(url) && url.scheme == 'http' &&
        url.authority == location.authority && url.pathSegments.length > 2 && url.pathSegments[1] == home;
    if (!throughHome(location) || !throughHome(directory.service.controlUrl) ||
        !throughHome(directory.service.scpdUrl)) {
      return null;
    }
  }
  Future<Set<String>> supportedActions() async {
    if (!paired && !await isLocalAddress(directory.service.controlUrl.authority)) return const <String>{};
    final advertised = await directory.playlistActions();
    return server.device.isGerbera ? advertised :
        advertised.difference({ContentDirectory.reorderPlaylistAction, ContentDirectory.updatePlaylistAction});
  }
  final actions = supportedActions();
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

/// The existing track rows become checkboxes only while choosing tracks.
typedef PlaylistTrackChoice = ({bool checked, VoidCallback? toggle});

class PlaylistTrackList extends StatefulWidget {
  final MediaServer server;
  final Iterable<DidlItem> tracks;
  final Widget Function(PlaylistTrackChoice? Function(DidlItem) choice) builder;
  const PlaylistTrackList({super.key, required this.server, required this.tracks, required this.builder});

  @override
  State<PlaylistTrackList> createState() => _PlaylistTrackListState();
}

class _PlaylistTrackListState extends State<PlaylistTrackList> {
  Set<String>? _selected;

  Future<void> _add(List<DidlItem> tracks) async {
    final handled = await _pickForTracks(context, widget.server, tracks);
    if (!mounted || handled == 0) return;
    setState(() {
      _selected?.removeAll(tracks.take(handled).map((track) => track.id));
      if (_selected?.isEmpty == true) _selected = null;
    });
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: AppServices.instance.serverPlaylists,
    builder: (context, enabled, _) {
      final eligible = widget.tracks.where((track) => _canReference(track, widget.server));
      return FutureBuilder<Set<String>>(
        future: enabled && eligible.isNotEmpty ? widget.server.contentDirectory.playlistActions() : null,
        builder: (context, snapshot) {
          final supported = snapshot.connectionState != ConnectionState.none &&
              snapshot.hasData && _supportsAppend(snapshot.data!);
          final selected = supported ? _selected : null;
          final remaining = {...?selected};
          final ordered = remaining.isEmpty ? const <DidlItem>[] :
              eligible.where((track) => remaining.remove(track.id)).toList();
          PlaylistTrackChoice? choice(DidlItem track) {
            if (selected == null) return null;
            final checked = selected.contains(track.id);
            return (checked: checked, toggle: !_canReference(track, widget.server) ? null : () => setState(() {
              if (checked) {
                selected.remove(track.id);
              } else {
                selected.add(track.id);
              }
            }));
          }
          return Column(children: [
            if (supported && selected == null)
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                onPressed: () => setState(() => _selected = {}),
                icon: const Icon(Icons.checklist), label: const Text('Select tracks'),
              ))
            else if (selected != null)
              Row(children: [
                IconButton(tooltip: 'Cancel selection', icon: const Icon(Icons.close),
                    onPressed: () => setState(() => _selected = null)),
                Expanded(child: Text('${ordered.length} selected')),
                TextButton.icon(onPressed: ordered.isEmpty ? null : () => _add(ordered),
                    icon: const Icon(Icons.playlist_add), label: const Text('Add to playlist')),
              ]),
            Expanded(child: widget.builder(choice)),
          ]);
        },
      );
    },
  );
}

typedef _SaveResult = ({String message, int handled});

Future<void> showPlaylistPicker(BuildContext context, MediaServer server, DidlItem track) async {
  await _pickForTracks(context, server, [track]);
}

/// Returns the number of tracks to remove from the selection. A lost response
/// may already have written the current track, so it must be checked by hand.
Future<int> _pickForTracks(BuildContext context, MediaServer server, List<DidlItem> tracks) async {
  if (!AppServices.instance.serverPlaylists.value ||
      tracks.isEmpty || !tracks.every((track) => _canReference(track, server))) {
    return 0;
  }
  final result = await showDialog<_SaveResult>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _PlaylistPicker(server: server, tracks: tracks),
  );
  if (result != null && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(result.message)));
  }
  return result?.handled ?? 0;
}

class _PlaylistPicker extends StatefulWidget {
  final MediaServer server;
  final List<DidlItem> tracks;
  const _PlaylistPicker({required this.server, required this.tracks});

  @override
  State<_PlaylistPicker> createState() => _PlaylistPickerState();
}

typedef _FolderContents = ({List<DidlContainer> entries, int? nextStart});

class _PlaylistPickerState extends State<_PlaylistPicker> {
  ContentDirectory get _directory => widget.server.contentDirectory;
  final _parents = <String, PlaylistDestination?>{};
  final _children = <String?, List<PlaylistDestination>>{};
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
  late bool _selectSoleFolder;

  @override
  void initState() {
    super.initState();
    _remembered = AppServices.instance.lastPlaylistDestination(widget.server);
    _selectSoleFolder = widget.server.device.isGerbera && _remembered == null;
    _discover(null);
  }

  @override
  void dispose() {
    for (final search in _searches.values) {
      search.cancel();
    }
    super.dispose();
  }

  PlaylistDestination _recordFolder(PlaylistDestination? parent, PlaylistDestination found) {
    final choice = (
      folder: found.folder,
      canCreate: found.canCreate,
      ancestors: [...?parent?.ancestors, if (parent != null) parent.folder, ...found.ancestors],
    );
    if (!_parents.containsKey(choice.folder.id)) {
      _parents[choice.folder.id] = parent;
      (_children[parent?.folder.id] ??= []).add(choice);
    }
    return choice;
  }

  void _discover(PlaylistDestination? parent, {BrowseResult? firstPage}) {
    final id = parent?.folder.id;
    if (_finished.contains(id) || _searches.containsKey(id)) return;
    _failed.remove(id);
    _searches[id] = _directory.playlistDestinations(
      below: id, device: widget.server.device, active: () => mounted, firstPage: firstPage,
    ).listen((found) {
      if (!mounted || _parents.containsKey(found.folder.id)) return;
      setState(() {
        final choice = _recordFolder(parent, found);
        if (_selectSoleFolder && _parents.length > 1) {
          _selectSoleFolder = false;
          // A second destination ends the nested uniqueness check. Its other
          // siblings will be loaded normally if the user opens this folder.
          if (parent != null) _searches.remove(id)?.cancel();
        }
        final wanted = _remembered;
        if (widget.server.device.isSubsonicBridge && parent == null) {
          _destination = choice;
          if (wanted != null && !listEquals(choice.folderPath, wanted.path)) _remembered = null;
          _reload();
          return;
        }
        if (wanted == null) return;
        final path = choice.folderPath;
        if (path.length > wanted.path.length || !listEquals(path, wanted.path.sublist(0, path.length))) return;
        if (path.length == wanted.path.length) {
          _destination = choice;
          _reload();
        } else {
          _discover(choice);
        }
      });
    }, onError: (Object error) {
      debugPrint('Could not find playlist destinations: $error');
      if (mounted) {
        setState(() {
          _selectSoleFolder = false;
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
        final only = _children[null]?.singleOrNull;
        if (_selectSoleFolder && only != null) {
          if (parent == null) {
            // Root discovery stops at writable folders. One may contain another.
            _discover(only);
          } else {
            _open(only);
          }
        }
      }
    }, cancelOnError: true);
  }

  Future<_FolderContents> _load(PlaylistDestination destination, {_FolderContents? previous}) async {
    final folderId = destination.folder.id;
    final entries = [...?previous?.entries];
    var start = previous?.nextStart ?? 0;
    while (true) {
      final page = await _directory.browse(folderId, start: start);
      if (!mounted || _destination != destination) return (entries: entries, nextStart: null);
      if (start == 0 && !widget.server.device.isSubsonicBridge) _discover(destination, firstPage: page);
      final wanted = _remembered;
      for (final entry in page.childContainers(folderId).where((entry) => entry.isWritablePlaylist)) {
        entries.add(entry);
        if (entry.id == wanted?.playlist && entry.title == wanted?.playlistTitle) _playlist = entry;
      }
      final next = page.nextStart(start);
      if (wanted == null || _playlist != null || next == null) {
        _remembered = null;
        return (entries: entries, nextStart: next);
      }
      start = next;
    }
  }

  void _reload({_FolderContents? previous}) {
    if (previous == null) {
      _playlist = null;
      _newName = null;
    }
    final destination = _destination;
    _listing = destination == null ? null : _load(destination, previous: previous);
    // A cached server error can arrive before FutureBuilder subscribes next frame.
    // It still receives the same result and displays the retry action.
    _listing?.ignore();
  }

  void _open(PlaylistDestination? destination) {
    setState(() {
      _selectSoleFolder = false;
      _remembered = null;
      _destination = destination;
      _error = null;
      _reload();
    });
  }

  Future<void> _newFolder(PlaylistDestination parent) async {
    var title = '';
    final name = await showDialog<String>(
      context: context,
      builder: (dialog) => StatefulBuilder(builder: (_, update) => AlertDialog(
        scrollable: true,
        title: const Text('New folder'),
        content: TextField(
          autofocus: true, decoration: const InputDecoration(labelText: 'Folder name'),
          onChanged: (value) => update(() => title = value.trim()),
          onSubmitted: (_) { if (title.isNotEmpty) Navigator.pop(dialog, title); },
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Cancel')),
          FilledButton(onPressed: title.isEmpty ? null : () => Navigator.pop(dialog, title), child: const Text('Create')),
        ],
      )),
    );
    if (name == null || !mounted || _writing || parent != _destination) return;
    setState(() {
      _writing = true;
      _error = null;
    });
    final parentId = parent.folder.id;
    final server = widget.server;
    final directory = server.contentDirectory;
    String? id;
    try {
      id = await directory.createFolder(parentId, name);
      server.playlistChanged(parentId, id);
      if (!mounted) return;
      final folder = await directory.metadata(id);
      if (folder is! DidlContainer || folder.id != id || id == parentId || folder.parentId != parentId ||
          folder.isPlaylist || !folder.canCreatePlaylist) {
        throw const FormatException('The new folder is not a writable playlist destination');
      }
      if (mounted) _open(_recordFolder(parent, (folder: folder, ancestors: const [], canCreate: true)));
    } on Object catch (error) {
      debugPrint('Could not open new playlist folder: $error');
      if (mounted) {
        setState(() {
          _error = id == null ? 'Could not confirm folder creation. Check the folder before retrying.'
              : 'Created “$name”, but could not open it as a playlist destination.';
          _finished.remove(parentId);
          _discover(parent);
        });
      }
    } finally {
      if (mounted) setState(() => _writing = false);
    }
  }

  Future<void> _save() async {
    final playlist = _playlist;
    final name = playlist?.title ?? _newName?.trim();
    if (_writing || !AppServices.instance.serverPlaylists.value ||
        name == null || (playlist == null && name.isEmpty)) {
      return;
    }
    setState(() => _writing = true);
    final server = widget.server;
    final tracks = widget.tracks;
    final destination = _destination!;
    final folderId = destination.folder.id;
    String? id = playlist?.id;
    var added = 0;
    late _SaveResult result;
    try {
      id ??= await server.contentDirectory.createPlaylist(folderId, name);
      for (final track in tracks) {
        await server.contentDirectory.addToPlaylist(id, track.id);
        added++;
      }
      final what = tracks.length == 1 ? '“${tracks.single.title}”' : '${tracks.length} tracks';
      result = (message: 'Added $what to “$name”', handled: added);
    } on Object catch (e) {
      debugPrint('Server playlist write failed: $e');
      final detail = playlist == null && id != null ? 'Created “$name”. ' : '';
      if (tracks.length == 1 || id == null) {
        if (id != null) server.playlistChanged(folderId, id);
        // A lost response can follow a successful write. Require a fresh choice.
        if (!mounted) return;
        setState(() {
          _error = '${detail}Could not finish saving. Check the playlist before retrying.';
          _writing = false;
          _reload();
        });
        return;
      }
      result = (message: '${detail}Confirmed $added of ${tracks.length} tracks in “$name”. '
          'Check whether “${tracks[added].title}” was added before selecting it again.', handled: added + 1);
    }
    server.playlistChanged(folderId, id);
    await AppServices.instance.rememberPlaylistDestination(server, destination, id, name);
    if (mounted) Navigator.pop(context, result);
  }

  Widget _folderBrowser() {
    final current = _destination;
    final id = current?.folder.id;
    final children = [...?_children[id]]
      ..sort((a, b) => a.folder.title.compareTo(b.folder.title));
    final path = current == null ? 'Select a folder' :
        [...current.ancestors, current.folder].map((part) => part.title).join(' / ');
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('Destination folder', style: Theme.of(context).textTheme.labelMedium),
      Row(children: [
        IconButton(
          tooltip: 'Up one level', icon: const Icon(Icons.arrow_upward),
          onPressed: current == null || _writing ? null : () => _open(_parents[id]),
        ),
        Expanded(child: Text(path)),
        if (current != null && current.canCreate && current.folder.canCreateFolder)
          TextButton.icon(
            onPressed: _writing ? null : () => _newFolder(current),
            icon: const Icon(Icons.create_new_folder_outlined),
            label: const Text('New folder'),
          ),
      ]),
      if (children.isNotEmpty)
        SizedBox(
          height: (children.length * 64.0).clamp(64.0, 208.0).toDouble(),
          child: ListView.builder(
            key: ValueKey(id), primary: false, padding: EdgeInsets.zero,
            itemCount: children.length,
            itemBuilder: (_, index) {
              final child = children[index];
              final name = child.folder.title;
              final ambiguous = (index > 0 && children[index - 1].folder.title == name) ||
                  (index + 1 < children.length && children[index + 1].folder.title == name);
              return ListTile(
                leading: const Icon(Icons.folder_outlined), title: Text(name),
                subtitle: ambiguous ? Text(child.ancestors.map((part) => part.title).join(' / ')) : null,
                trailing: const Icon(Icons.chevron_right),
                onTap: _writing ? null : () => _open(child),
              );
            },
          ),
        ),
      if (_searches.containsKey(id)) const LinearProgressIndicator(),
      if (_failed.contains(id)) ...[
        const Text('Could not load all destination folders.'),
        TextButton(onPressed: _writing ? null : () => setState(() => _discover(current)),
            child: const Text('Retry folders')),
      ] else if (children.isEmpty && _finished.contains(id))
        Text(current == null ? 'No writable destination folders.' : 'No writable subfolders.'),
    ]);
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
                Text(widget.tracks.length == 1 ? widget.tracks.single.title : '${widget.tracks.length} tracks selected',
                    maxLines: 2, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 16),
                if (!widget.server.device.isSubsonicBridge)
                  _folderBrowser()
                else if (_searches.containsKey(null))
                  const LinearProgressIndicator()
                else if (_failed.contains(null))
                  TextButton(onPressed: () => setState(() => _discover(null)), child: const Text('Retry playlists'))
                else if (destination == null)
                  const Text('No writable playlists on this server.'),
                const SizedBox(height: 12),
                if (_writing || loading)
                  const LinearProgressIndicator()
                else if (destination != null && snapshot.hasError) ...[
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
                      onPressed: () => setState(() => _reload(previous: contents)),
                      child: const Text('Load more'),
                    ),
                ],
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
