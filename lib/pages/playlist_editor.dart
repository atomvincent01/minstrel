import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

enum PlaylistEditResult { saved, deleted }

/// Edits one server playlist. Reordering working rows never changes the playback queue.
class PlaylistEditor extends StatefulWidget {
  final DidlContainer playlist;
  final ContentDirectory directory;
  final Set<String> actions;

  const PlaylistEditor({super.key, required this.playlist, required this.directory, required this.actions});

  @override
  State<PlaylistEditor> createState() => _PlaylistEditorState();
}

class _PlaylistEditorState extends State<PlaylistEditor> {
  List<DidlItem> _original = const [];
  List<DidlItem> _tracks = [];
  bool _loading = false;
  bool _writing = false;
  bool _unsupportedOrder = false;
  String? _error;

  bool get _canReorder => !_unsupportedOrder && widget.actions.contains(ContentDirectory.reorderPlaylistAction);
  bool get _canDelete => widget.actions.contains(ContentDirectory.deletePlaylistAction);
  static List<String> _ids(List<DidlItem> tracks) => [for (final track in tracks) track.id];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final id = widget.playlist.id;
    setState(() {
      _error = null;
      _loading = true;
    });
    try {
      final tracks = <DidlItem>[];
      final ids = <String>{};
      await for (final page in widget.directory.browseAll(id)) {
        if (!mounted) return;
        for (final entry in page) {
          if (entry is! DidlItem || entry.parentId != id || entry.id.isEmpty ||
              entry.id.contains(',') || !ids.add(entry.id)) {
            throw const FormatException('Missing or ambiguous playlist entry ID');
          }
          tracks.add(entry);
        }
      }
      if (!mounted) return;
      _original = tracks;
      _tracks = [...tracks];
    } on Object catch (e) {
      debugPrint('Could not read playlist $id: $e');
      if (mounted) _error = 'Could not load this playlist. Check the server and try again.';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _write(PlaylistEditResult operation) async {
    if (_writing || _loading || _error != null) return;
    if (operation == PlaylistEditResult.deleted) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Delete playlist?'),
          content: Text('Delete “${widget.playlist.title}” from the server?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() => _writing = true);
    try {
      if (operation == PlaylistEditResult.deleted) {
        await widget.directory.deletePlaylist(widget.playlist.id);
      } else {
        await widget.directory.reorderPlaylist(widget.playlist.id, _ids(_original), _ids(_tracks));
      }
      if (mounted) Navigator.pop(context, operation);
    } on Object catch (e) {
      debugPrint('Could not confirm playlist change: $e');
      if (!mounted) return;
      setState(() {
        _writing = false;
        final reorderError = e is UpnpActionException && e.action == ContentDirectory.reorderPlaylistAction
            ? e.code : null;
        if (reorderError == 801) {
          _unsupportedOrder = true;
          _tracks = _original;
          return;
        }
        _error = reorderError == 800
            ? 'The playlist changed on the server. Reload to edit its current order.'
            : 'Could not confirm the change. Reload to check the playlist.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ready = !_loading && !_writing && _error == null;
    final reorder = ready && _canReorder;
    return PopScope(
      canPop: !_writing,
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            tooltip: 'Cancel',
            icon: const Icon(Icons.close),
            onPressed: _writing ? null : () => Navigator.pop(context),
          ),
          title: Text(widget.playlist.title),
          actions: [
            if (_canDelete)
              IconButton(
                tooltip: 'Delete playlist',
                icon: const Icon(Icons.delete_outline),
                onPressed: ready ? () => _write(PlaylistEditResult.deleted) : null,
              ),
            if (_canReorder)
              TextButton(
                onPressed: reorder && !listEquals(_original, _tracks) ? () => _write(PlaylistEditResult.saved) : null,
                child: const Text('Save'),
              ),
          ],
        ),
        body: Column(children: [
          if (_loading || _writing) const LinearProgressIndicator(),
          if (_error != null)
            MaterialBanner(
              content: Text(_error!),
              actions: [TextButton(onPressed: _load, child: const Text('Reload'))],
            ),
          if (_unsupportedOrder)
            const Padding(padding: EdgeInsets.all(16), child: Text('The server cannot reorder this playlist format.')),
          if (ready && _tracks.isEmpty) const Padding(padding: EdgeInsets.all(24), child: Text('Empty playlist')),
          Expanded(
            child: ReorderableListView.builder(
              buildDefaultDragHandles: false,
              itemCount: _tracks.length,
              onReorderItem: (from, to) {
                if (reorder) setState(() => _tracks.insert(to, _tracks.removeAt(from)));
              },
              itemBuilder: (context, index) {
                final track = _tracks[index];
                return ListTile(
                  key: ValueKey(track.id),
                  leading: Text('${index + 1}'),
                  title: Text(track.title),
                  subtitle: track.performer == null ? null : Text(track.performer!),
                  trailing: !_canReorder ? null : ReorderableDragStartListener(
                    key: ValueKey('drag-${track.id}'),
                    index: index,
                    enabled: reorder,
                    child: const Padding(padding: EdgeInsets.all(10), child: Icon(Icons.drag_handle)),
                  ),
                );
              },
            ),
          ),
        ]),
      ),
    );
  }
}
