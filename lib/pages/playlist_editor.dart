import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show BoxHitTestResult, RenderMetaData;
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../widgets/cover_art.dart';

enum PlaylistEditResult { saved, deleted }

Future<bool> deleteServerPlaylist(BuildContext context, ContentDirectory directory, DidlContainer playlist) =>
    confirmPlaylistChange(context, directory, playlist, rename: false);

/// Confirms a single server write. Both the playlist menu and the editor use this dialog.
Future<bool> confirmPlaylistChange(BuildContext context, ContentDirectory directory, DidlContainer playlist,
    {required bool rename}) async {
  var writing = false;
  var name = playlist.title;
  String? nameError;
  Object? failure;
  final changed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialog) => StatefulBuilder(builder: (_, update) => PopScope(
      canPop: !writing,
      child: AlertDialog(
        scrollable: true,
        title: Text(rename ? 'Rename playlist' : 'Delete playlist?'),
        content: rename ? TextFormField(
          initialValue: playlist.title,
          autofocus: true,
          enabled: !writing,
          decoration: InputDecoration(labelText: 'Playlist name', errorText: nameError, errorMaxLines: 3),
          onChanged: (value) => update(() {
            name = value.trim();
            nameError = null;
          }),
        ) : Text('Delete “${playlist.title}” from the server?'),
        actions: [
          TextButton(onPressed: writing ? null : () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          FilledButton(onPressed: writing || (rename && (name.isEmpty || name == playlist.title || nameError != null)) ? null : () async {
            if (writing) return;
            update(() => writing = true);
            try {
              if (rename) {
                await directory.renamePlaylist(playlist.id, playlist.title, name);
              } else {
                await directory.deletePlaylist(playlist.id);
              }
            } on Object catch (e) {
              if (rename && e is UpnpActionException && e.code == 703 && dialog.mounted) {
                update(() {
                  writing = false;
                  nameError = 'Choose another name. This name is invalid or already in use.';
                });
                return;
              }
              failure = e;
            }
            if (dialog.mounted) Navigator.pop(dialog, failure == null);
          }, child: Text(rename ? (writing ? 'Renaming…' : 'Rename') : (writing ? 'Deleting…' : 'Delete'))),
        ],
      ),
    )),
  );
  if (failure case final error?) throw error;
  return changed == true;
}

/// Edits a draft of one server playlist, independently of the playback queue.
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
  final _selected = <String>{};
  final _groupDrag = VerticalMultiDragGestureRecognizer();
  _SelectionDrag? _activeDrag;
  List<DidlItem>? _preview;
  List<DidlItem>? _intended;
  bool _loading = false;
  PlaylistEditResult? _pending;
  bool get _writing => _pending != null;
  bool _unsupportedOrder = false;
  String? _error;

  bool get _nativeUpdate => widget.actions.contains(ContentDirectory.updatePlaylistAction);
  bool get _nativeReorder => _nativeUpdate || widget.actions.contains(ContentDirectory.reorderPlaylistAction);
  bool get _canReorder => !_unsupportedOrder && _original.length > 1 &&
      (_nativeReorder || ContentDirectory.supportsReferenceReorder(widget.actions));
  bool get _canDelete => widget.actions.contains(ContentDirectory.deletePlaylistAction);
  bool get _canRemove => !_unsupportedOrder && (_nativeUpdate || (!_nativeReorder && _canDelete));
  static List<String> _ids(List<DidlItem> tracks) => [for (final track in tracks) track.id];

  bool _isSelected(DidlItem track) => _selected.contains(track.id);
  bool _inGroup(DidlItem track) => _selected.length > 1 && _isSelected(track);

  @override
  void dispose() {
    _activeDrag?.stop();
    _groupDrag.dispose();
    super.dispose();
  }

  void _removeTracks(DidlItem track) => setState(() {
    if (_isSelected(track)) {
      _tracks.removeWhere(_isSelected);
      _selected.clear();
    } else {
      _tracks.remove(track);
    }
  });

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
      await for (final entry in widget.directory.playlistEntries(id)) {
        if (!mounted) return;
        tracks.add(entry);
      }
      if (!mounted) return;
      _unsupportedOrder = _nativeReorder
          ? tracks.any((entry) => entry.id.contains(','))
          : !ContentDirectory.canReorderReferences(id, tracks);
      final intended = _intended;
      if (intended != null && listEquals(
          [for (final entry in intended) (entry.id, entry.refId)],
          [for (final entry in tracks) (entry.id, entry.refId)])) {
        _intended = null;
      }
      _selected.clear();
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
    setState(() => _pending = operation);
    try {
      if (operation == PlaylistEditResult.deleted) {
        if (!await deleteServerPlaylist(context, widget.directory, widget.playlist)) {
          if (mounted) setState(() => _pending = null);
          return;
        }
      } else if (_nativeReorder) {
        final save = _nativeUpdate ? widget.directory.updatePlaylist : widget.directory.reorderPlaylist;
        await save(widget.playlist.id, _ids(_original), _ids(_tracks));
      } else {
        await widget.directory.reorderPlaylistReferences(widget.playlist.id, _original, _tracks);
      }
      if (mounted) Navigator.pop(context, operation);
    } on Object catch (e) {
      debugPrint('Could not confirm playlist change: $e');
      if (!mounted) return;
      setState(() {
        _pending = null;
        if (operation == PlaylistEditResult.saved && !_nativeReorder) {
          _intended = List.of(_tracks);
          _error = switch (e) {
            PlaylistReferenceException(failure: PlaylistReferenceFailure.stale) =>
              'The playlist changed on the server. Reload to see its current order.',
            PlaylistReferenceException(failure: PlaylistReferenceFailure.unsupported) =>
              'This server cannot edit these playlist entries. Reload to check the playlist.',
            PlaylistReferenceException(failure: PlaylistReferenceFailure.unconfirmed) =>
              'The save may be incomplete. Reload to see which entries are on the server.',
            _ => 'Could not read the playlist before saving. Reload to check the playlist.',
          };
          return;
        }
        final reorderError = e is UpnpActionException &&
            e.action == (_nativeUpdate ? ContentDirectory.updatePlaylistAction : ContentDirectory.reorderPlaylistAction)
            ? e.code : null;
        if (reorderError == 801) {
          _unsupportedOrder = true;
          _tracks = _original;
          _selected.clear();
          return;
        }
        _error = reorderError == 800
            ? 'The playlist changed on the server. Reload to edit its current order.'
            : 'Could not confirm the change. Reload to check the playlist.';
      });
    }
  }

  void _moveTracks(int from, int to) {
    if (from == to) return;
    setState(() {
      if (!_inGroup(_tracks[from])) {
        _tracks.insert(to, _tracks.removeAt(from));
        return;
      }
      // Flutter's destination counts the dragged row as already removed.
      // Translate that gap to an index among the unselected rows.
      final gap = to > from ? to + 1 : to;
      _tracks = _groupAt(_tracks.take(gap).where((track) => !_isSelected(track)).length);
    });
  }

  List<DidlItem> _groupAt(int gap) => _tracks.where((track) => !_isSelected(track)).toList()
    ..insertAll(gap, _tracks.where(_isSelected));

  // Keep the gesture on the editor: the original handle may leave the viewport
  // as soon as the selected rows come together. Only release commits the preview.
  void _dragSelection(PointerDownEvent event, ScrollableState scrollable, DidlItem track) {
    _groupDrag.onStart = (position) {
      if (_activeDrag != null || !_inGroup(track) || _writing || !_tracks.contains(track)) return null;
      final offset = _tracks.takeWhile((item) => item.id != track.id).where(_isSelected).length;
      final lastGap = _tracks.length - _selected.length;
      var gap = -1;
      return _activeDrag = _SelectionDrag(scrollable, position, (row) {
        final next = row == null ? lastGap : (row - offset).clamp(0, lastGap);
        if (gap == next) return;
        gap = next;
        setState(() => _preview = _groupAt(gap));
      }, (accept) {
        _activeDrag = null;
        setState(() {
          if (accept && _preview != null) _tracks = _preview!;
          _preview = null;
        });
      });
    };
    _groupDrag.addPointer(event);
  }

  Widget _dragHandle(BuildContext context, int index, DidlItem track, bool group, bool enabled) {
    final key = ValueKey('drag-${track.id}');
    final handle = Tooltip(
      message: group ? 'Move ${_selected.length} selected tracks' : 'Move track',
      child: Padding(padding: const EdgeInsets.all(12), child: Badge(
        isLabelVisible: group,
        label: Text('${_selected.length}'),
        child: const Icon(Icons.drag_handle),
      )),
    );
    if (!group) return ReorderableDragStartListener(key: key, index: index, enabled: enabled, child: handle);
    return Listener(
      key: key,
      behavior: HitTestBehavior.opaque,
      onPointerDown: enabled ? (event) => _dragSelection(event, Scrollable.of(context), track) : null,
      child: handle,
    );
  }

  Widget _trackRow(DidlItem track, int index, {Widget? actions}) => MetaData(
    key: ValueKey(track.id),
    metaData: (playlistIndex: index,),
    behavior: HitTestBehavior.opaque,
    child: ListTile(
      tileColor: actions != null && _isSelected(track) ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.14) : null,
      minLeadingWidth: 0,
      horizontalTitleGap: 8,
      leading: Row(mainAxisSize: MainAxisSize.min, children: [
        if (AppServices.instance.trackArtwork.value && track.isAudio)
          Padding(padding: const EdgeInsets.only(right: 8), child: CoverArt(track.albumArt, size: 32)),
        Text('${index + 1}'),
      ]),
      title: Text(track.title),
      subtitle: track.performer == null ? null : Text(track.performer!),
      trailing: actions,
    ),
  );

  Future<void> _showIntendedOrder(List<DidlItem> draft) => showDialog<void>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('Intended order'),
      content: SizedBox(
        width: 420,
        height: 360,
        child: ListView.builder(itemCount: draft.length, itemBuilder: (_, i) => _trackRow(draft[i], i)),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Close')),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: AppServices.instance.trackArtwork,
    builder: _buildEditor,
  );

  Widget _buildEditor(BuildContext context, Widget? _) {
    final ready = !_loading && !_writing && _error == null && _preview == null;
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
            if (_canReorder || _canRemove)
              TextButton(
                onPressed: ready && !listEquals(_original, _tracks) ? () => _write(PlaylistEditResult.saved) : null,
                child: const Text('Save'),
              ),
          ],
        ),
        body: Column(children: [
          if (_loading || _pending == PlaylistEditResult.saved) const LinearProgressIndicator(),
          if (_error != null)
            MaterialBanner(
              content: Text(_error!),
              actions: [TextButton(onPressed: _load, child: const Text('Reload'))],
            ),
          if (_intended case final draft?)
            Align(alignment: Alignment.centerRight,
                child: TextButton(onPressed: () => _showIntendedOrder(draft), child: const Text('Intended order'))),
          if (_unsupportedOrder)
            const Padding(padding: EdgeInsets.all(16), child: Text('The server cannot edit this playlist format.')),
          if (ready && _tracks.isEmpty) const Padding(padding: EdgeInsets.all(24), child: Text('Empty playlist')),
          Expanded(
            child: ReorderableListView.builder(
              buildDefaultDragHandles: false,
              itemCount: _tracks.length,
              onReorderItem: (from, to) {
                if (reorder) _moveTracks(from, to);
              },
              itemBuilder: (context, index) {
                final track = (_preview ?? _tracks)[index];
                final group = _inGroup(track);
                return _trackRow(track, index,
                  actions: Row(mainAxisSize: MainAxisSize.min, children: [
                    if (_canRemove)
                      IconButton(
                        key: ValueKey('remove-${track.id}'),
                        tooltip: group ? 'Remove ${_selected.length} selected tracks from playlist'
                            : 'Remove track ${index + 1}, ${track.title}, from playlist',
                        icon: const Icon(Icons.remove_circle_outline),
                        onPressed: ready ? () => _removeTracks(track) : null,
                      ),
                    if (_canReorder || (_canRemove && _original.length > 1))
                      Checkbox(
                        key: ValueKey('select-${track.id}'),
                        value: _isSelected(track),
                        semanticLabel: 'Select track ${index + 1}, ${track.title}',
                        onChanged: !ready ? null : (checked) => setState(() {
                          if (checked == true) {
                            _selected.add(track.id);
                          } else {
                            _selected.remove(track.id);
                          }
                        }),
                      ),
                    if (_canReorder) _dragHandle(context, index, track, group, reorder),
                  ]),
                );
              },
            ),
          ),
        ]),
      ),
    );
  }
}

/// Follow the row under the finger, even if its height changes or the list scrolls.
class _SelectionDrag extends Drag {
  final ValueChanged<int?> onRow;
  final ValueChanged<bool> onFinish;
  final RenderBox _viewport;
  Offset _pointer;
  EdgeDraggingAutoScroller? _scroller;

  _SelectionDrag(ScrollableState scrollable, this._pointer, this.onRow, this.onFinish)
      : _viewport = scrollable.context.findRenderObject()! as RenderBox {
    _scroller = EdgeDraggingAutoScroller(scrollable, velocityScalar: 50, onScrollViewScrolled: _updateRow);
  }

  @override
  void update(DragUpdateDetails details) {
    _pointer += details.delta;
    _updateRow();
  }

  void _updateRow() {
    final scroller = _scroller;
    if (scroller == null || !_viewport.attached || _viewport.size.isEmpty) return;
    final size = _viewport.size;
    final y = _viewport.globalToLocal(_pointer).dy.clamp(0.0, size.height - 1);
    final hit = BoxHitTestResult();
    _viewport.hitTest(hit, position: Offset(size.width / 2, y));
    // A short playlist can leave empty space below the last row.
    int? row;
    for (final entry in hit.path) {
      if (entry.target case RenderMetaData(metaData: (playlistIndex: int index))) {
        row = index;
        break;
      }
    }
    onRow(row);
    scroller.startAutoScrollIfNecessary(
      Rect.fromCenter(center: _pointer, width: 1, height: size.height.clamp(0.0, 48.0)),
    );
  }

  void stop() {
    _scroller?.stopAutoScroll();
    _scroller = null;
  }

  @override
  void end(DragEndDetails details) {
    stop();
    onFinish(true);
  }

  @override
  void cancel() {
    stop();
    onFinish(false);
  }
}
