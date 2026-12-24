import 'dart:collection';

import 'package:xml/xml.dart';

import 'didl.dart';
import 'device.dart';
import 'protocol_info.dart';
import 'soap.dart';
import 'upnp_time.dart';
import 'xml_util.dart';

/// A renderer's volume scale. When [min] equals [max] the volume is fixed.
typedef VolumeRange = ({int min, int max});

typedef PlaylistDestination = ({DidlContainer folder, List<DidlContainer> ancestors, bool canCreate});

class BrowseResult {
  final List<DidlObject> objects;
  final int totalMatches;
  final int updateId;
  final int? numberReturned;

  const BrowseResult(this.objects, this.totalMatches, this.updateId, {this.numberReturned});

  Iterable<DidlContainer> childContainers(String parentId) => objects.whereType<DidlContainer>()
      .where((child) => child.id.isNotEmpty && child.id != parentId && child.parentId == parentId);

  /// Some servers return short pages or report 0 when the total is unknown.
  int? nextStart(int start) {
    final next = start + objects.length;
    return objects.isEmpty || (totalMatches > 0 && next >= totalMatches) ? null : next;
  }
}

enum PlaylistReferenceFailure { stale, unsupported, unconfirmed }

class PlaylistReferenceException implements Exception {
  final PlaylistReferenceFailure failure;
  final Object? cause;

  const PlaylistReferenceException(this.failure, [this.cause]);

  @override
  String toString() => 'Playlist reference reorder: ${failure.name}${cause == null ? '' : ' ($cause)'}';
}

/// ContentDirectory:1 client.
class ContentDirectory {
  static const reorderPlaylistAction = 'X_gerbera.io_ReorderPlaylist';
  static const updatePlaylistAction = 'X_gerbera.io_UpdatePlaylist';
  static const appendPlaylistAction = 'X_gerbera.io_AppendPlaylist';
  static const movePlaylistAction = 'X_gerbera.io_MovePlaylist';
  static const renamePlaylistAction = 'UpdateObject';
  static const deletePlaylistAction = 'DestroyObject';
  static const createReferenceAction = 'CreateReference';
  final SoapClient _soap;
  final UpnpService service;
  Future<Set<String>>? _playlistActions;

  ContentDirectory(this._soap, this.service);

  Future<BrowseResult> browse(
    String objectId, {
    int start = 0,
    int count = 200,
    String filter = '*',
    String sort = '',
  }) =>
      _query('Browse', {
        'ObjectID': objectId,
        'BrowseFlag': 'BrowseDirectChildren',
        'Filter': filter,
        'StartingIndex': start,
        'RequestedCount': count,
        'SortCriteria': sort,
      });

  Future<DidlObject?> metadata(String objectId) async {
    final r = await _query('Browse', {
      'ObjectID': objectId,
      'BrowseFlag': 'BrowseMetadata',
      'Filter': '*',
      'StartingIndex': 0,
      'RequestedCount': 0,
      'SortCriteria': '',
    });
    return r.objects.firstOrNull;
  }

  Future<BrowseResult> search(
    String containerId,
    String criteria, {
    int start = 0,
    int count = 200,
  }) =>
      _query('Search', {
        'ContainerID': containerId,
        'SearchCriteria': criteria,
        'Filter': '*',
        'StartingIndex': start,
        'RequestedCount': count,
        'SortCriteria': '',
      });

  /// All children of [objectId], fetched page by page. Servers may return
  /// fewer than requested per page, and some report TotalMatches as 0 when
  /// unknown, so paging stops on an empty page.
  Stream<List<DidlObject>> browseAll(String objectId, {int pageSize = 200}) =>
      _browsePages(objectId, pageSize).map((page) => page.objects).where((objects) => objects.isNotEmpty);

  Stream<BrowseResult> _browsePages(String objectId, int pageSize, {String filter = '*', BrowseResult? firstPage}) async* {
    var start = 0;
    while (true) {
      final page = start == 0 && firstPage != null ? firstPage :
          await browse(objectId, start: start, count: pageSize, filter: filter);
      yield page;
      final next = page.nextStart(start);
      if (next == null) return;
      start = next;
    }
  }

  /// The next selectable folders below [below]. Read-only ancestors stay in the
  /// path to distinguish equally named folders. A writable subtree is explored
  /// only when selected, including empty folders that advertise playlist creation.
  Stream<PlaylistDestination> playlistDestinations({
    String? below,
    UpnpDevice? device,
    bool forMove = false,
    bool Function()? active,
    BrowseResult? firstPage,
  }) async* {
    final actions = await playlistActions();
    if (active?.call() == false || (forMove && device?.isGerbera != true) ||
        !actions.contains(forMove ? movePlaylistAction : createReferenceAction)) {
      return;
    }
    final create = forMove || actions.contains('CreateObject');
    final start = below ?? '0';
    // Launchpad publishes the account's flat playlist collection directly under
    // the root. Browsing its artists and albums cannot produce another target.
    if (below == null && device?.isSubsonicBridge == true) {
      final folder = await metadata('playlists');
      if (active?.call() != false && create && folder is DidlContainer &&
          folder.id == 'playlists' && folder.parentId == '0' && folder.canCreatePlaylist) {
        yield (folder: folder, ancestors: const [], canCreate: true);
      }
      return;
    }
    (Object, StackTrace)? failure;
    DidlContainer? root;
    if (below == null && !forMove) {
      try {
        final object = await metadata(start);
        if (object is DidlContainer && object.id == start && !object.isPlaylist) root = object;
      } on Object catch (e, stack) {
        failure = (e, stack); // A server can still allow browsing the children.
      }
      if (active?.call() == false) return;
      if (create && root != null && root.canCreatePlaylist) {
        yield (folder: root, ancestors: const [], canCreate: true);
        return;
      }
    }
    final seen = {start};
    final pending = Queue<({String id, DidlContainer? owner, List<DidlContainer> ancestors})>()
      ..add((id: start, owner: root, ancestors: const []));
    while (pending.isNotEmpty && active?.call() != false) {
      final (:id, :owner, :ancestors) = pending.removeFirst();
      try {
        var pages = _browsePages(id, 200, firstPage: id == start ? firstPage : null,
            filter: '@childCount,upnp:createClass,upnp:createClass@includeDerived')
            .map((page) => page.childContainers(id));
        final gerberaRoot = below == null && id == '0' && device?.isGerbera == true;
        final appendOnly = !create && owner != null && !owner.restricted;
        if (gerberaRoot || appendOnly) {
          final folders = <DidlContainer>[];
          var canAppend = false;
          await for (final page in pages) {
            if (active?.call() == false) return;
            if (appendOnly && page.any((c) => c.isWritablePlaylist)) {
              canAppend = true;
              break;
            }
            folders.addAll(page);
          }
          if (canAppend) {
            yield (folder: owner!, ancestors: ancestors, canCreate: false);
            continue;
          }
          // Gerbera grants playlist creation only on the physical tree. Its
          // filesystem root is ID 1; honor its visibility in normal Browse.
          final physical = gerberaRoot ? folders.where((c) => c.id == '1' && !c.isPlaylist).singleOrNull : null;
          if (forMove && physical == null) return;
          pages = Stream.value(physical == null ? folders : [physical]);
        }
        final path = owner == null || id == '0' ? ancestors : [...ancestors, owner];
        await for (final page in pages) {
          if (active?.call() == false) return;
          for (final folder in page) {
            if (folder.isPlaylist || !seen.add(folder.id)) continue;
            if (create && folder.canCreatePlaylist) {
              yield (folder: folder, ancestors: path, canCreate: true);
            } else if (folder.childCount != 0) {
              pending.add((id: folder.id, owner: folder, ancestors: path));
            }
          }
        }
      } on Object catch (e, stack) {
        failure ??= (e, stack); // Finish the other branches before reporting a partial result.
      }
    }
    if (failure case (final error, final stack) when active?.call() != false) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Complete, ordered occurrences. Stopping the stream also stops paging.
  Stream<DidlItem> playlistEntries(String playlistId) => _checkedChildren<DidlItem>(playlistId);

  /// Read every disc in server order. A partial album must never reach the picker.
  Future<List<DidlItem>> albumTracks(String albumId) async {
    final tracks = <DidlItem>[];
    final visited = <String>{};
    Future<void> collect(String id) async {
      if (!visited.add(id)) throw const FormatException('Repeated album container');
      await for (final child in _checkedChildren<DidlObject>(id)) {
        if (child is DidlContainer) {
          if (!child.isPlaylist) await collect(child.id);
        } else if (child is DidlItem && child.isAudio) {
          tracks.add(child);
        }
      }
    }

    await collect(albumId);
    return tracks;
  }

  Stream<T> _checkedChildren<T extends DidlObject>(String parentId) async* {
    final seen = <String>{};
    BrowseResult? first;
    await for (final page in _browsePages(parentId, 200)) {
      first ??= page;
      if (page.updateId != first.updateId || page.totalMatches != first.totalMatches ||
          (page.numberReturned != null && page.numberReturned != page.objects.length) ||
          (page.totalMatches > 0 && (seen.length + page.objects.length > page.totalMatches || page.objects.isEmpty))) {
        throw const FormatException('Container changed or the server returned an incomplete page');
      }
      for (final entry in page.objects) {
        if (entry is! T || entry.parentId != parentId ||
            entry.id.trim().isEmpty || entry.id == parentId || !seen.add(entry.id)) {
          throw const FormatException('Missing or ambiguous child ID');
        }
        yield entry;
      }
    }
  }

  /// Only the writable container can be replaced, never its playlistItem file.
  Future<DidlContainer?> playlistMoveConflict(DidlContainer playlist, DidlContainer folder) async {
    if (!playlist.isWritablePlaylist || playlist.id.trim().isEmpty || playlist.title.trim().isEmpty ||
        folder.isPlaylist || !folder.canCreatePlaylist || folder.id.trim().isEmpty ||
        folder.id == playlist.id || folder.id == playlist.parentId) {
      throw StateError('Invalid playlist or destination folder');
    }
    DidlContainer? conflict;
    await for (final child in _checkedChildren<DidlObject>(folder.id)) {
      if (child.id == playlist.id) throw StateError('Playlist already in this folder');
      if (child is! DidlContainer || !child.isPlaylist || child.title != playlist.title) continue;
      if (!child.isWritablePlaylist || conflict != null) {
        throw StateError('Read-only or ambiguous playlist at destination');
      }
      conflict = child;
    }
    return conflict;
  }

  /// The audio tracks under [containerId], depth first, for queueing a
  /// whole album, work or composer.
  ///
  /// Libraries often list the same track under several branches (MinimServer
  /// shows a composer's tracks by album, as a flat list and by artist), so
  /// tracks are de-duplicated by URL. [maxTracks] and [maxRequests] bound the
  /// work for very large containers.
  Future<List<DidlItem>> collectTracks(
    String containerId, {
    int maxTracks = 1000,
    int maxRequests = 200,
  }) async {
    final tracks = <DidlItem>[];
    final seen = <String>{};
    var requests = 0;

    Future<void> visit(String id) async {
      final children = <DidlObject>[];
      var start = 0;
      while (requests < maxRequests) {
        requests++;
        final page = await browse(id, start: start);
        children.addAll(page.objects);
        final next = page.nextStart(start);
        if (next == null) break;
        start = next;
      }
      for (final c in children) {
        if (tracks.length >= maxTracks) return;
        if (c is DidlItem && c.isAudio) {
          final key = c.resources.firstOrNull?.uri.toString() ?? c.id;
          if (seen.add(key)) tracks.add(c);
        }
      }
      for (final c in children) {
        if (tracks.length >= maxTracks || requests >= maxRequests) return;
        if (c is DidlContainer) await visit(c.id);
      }
    }

    await visit(containerId);
    return tracks;
  }

  /// Container IDs are server-specific and independent of translated folder names.
  Future<String?> containerShortcut(String name) async {
    final xml = (await _invoke('GetFeatureList', const {}))['FeatureList'];
    if (xml == null || xml.trim().isEmpty) return null;
    try {
      final root = XmlDocument.parse(xml).rootElement;
      for (final shortcut in root.descendants$('shortcut')) {
        final id = shortcut.attr('objectID')?.trim();
        if (shortcut.attr('name') == name && id != null && id.isNotEmpty && id != '0') return id;
      }
    } on XmlException {
      // Some devices return an incomplete optional feature list.
    }
    return null;
  }

  Future<String> searchCapabilities() async =>
      (await _invoke('GetSearchCapabilities', const {}))['SearchCaps'] ??
          '';

  /// The server may support appending to playlists without creating them.
  Future<Set<String>> playlistActions() =>
      _playlistActions ??= _soap.actionNames(service.scpdUrl).onError((Object error, StackTrace stack) {
        _playlistActions = null; // The next menu can retry after a network failure.
        Error.throwWithStackTrace(error, stack);
      });

  static bool supportsReferenceReorder(Set<String> actions, {bool needsAppend = true}) =>
      actions.contains(deletePlaylistAction) && (!needsAppend || actions.contains(createReferenceAction));

  static bool canReorderReferences(String playlistId, List<DidlItem> entries) {
    final unavailable = {'0', '-1'};
    if (playlistId.trim().isEmpty || !unavailable.add(playlistId)) return false;
    for (final entry in entries) {
      if (entry.restricted || entry.parentId != playlistId || entry.id.trim().isEmpty ||
          !unavailable.add(entry.id) || (entry.refId?.trim().isEmpty ?? true)) {
        return false;
      }
    }
    return entries.every((entry) => !unavailable.contains(entry.refId));
  }

  /// Creates an empty playlist and returns its server-assigned object ID.
  Future<String> createPlaylist(String folderId, String title) =>
      _createContainer(folderId, title, DidlContainer.playlistClass);

  Future<String> createFolder(String parentId, String title) =>
      _createContainer(parentId, title, DidlContainer.folderClass);

  Future<String> _createContainer(String folderId, String title, String type) => _writePlaylist(
        'CreateObject',
        {
          'ContainerID': folderId,
          'Elements': wrapDidlLite('<container id="" parentID="${xmlEscape(folderId)}" restricted="0">'
              '<dc:title>${xmlEscape(title)}</dc:title>'
              '<upnp:class>$type</upnp:class></container>'),
        },
        'ObjectID',
      );

  /// Appends a track from this server and returns the new reference's ID.
  Future<String> addToPlaylist(String playlistId, String trackId) => _writePlaylist(
        createReferenceAction, {'ContainerID': playlistId, 'ObjectID': trackId}, 'NewID',
      );

  /// Supply [replaceId] only after confirmation of that specific conflict.
  Future<String> movePlaylist(String playlistId, String destinationId, {String? replaceId}) => _writePlaylist(
        movePlaylistAction, {'ObjectID': playlistId, 'DestinationID': destinationId, 'ReplaceID': replaceId ?? ''}, 'NewID',
      );

  /// Older Gerbera versions accept only a permutation of all occurrences.
  Future<void> reorderPlaylist(String playlistId, List<String> expectedOrder, List<String> newOrder) =>
      updatePlaylist(playlistId, expectedOrder, newOrder, reorderOnly: true);

  /// Saves occurrence IDs in one request. Omitted occurrences are removed.
  Future<void> updatePlaylist(String playlistId, List<String> expectedOrder, List<String> newOrder,
      {bool reorderOnly = false}) =>
      _editPlaylist(reorderOnly ? reorderPlaylistAction : updatePlaylistAction, playlistId, expectedOrder, 'NewOrder', newOrder);

  /// Gerbera verifies the complete ordered result before acknowledging this write.
  Future<void> appendPlaylist(String playlistId, List<String> expectedOrder, List<String> objectIds) =>
      _editPlaylist(appendPlaylistAction, playlistId, expectedOrder, 'ObjectIDs', objectIds);

  Future<void> _editPlaylist(String action, String playlistId, List<String> expectedOrder,
      String argument, List<String> ids) async {
    if (expectedOrder.followedBy(ids).any((id) => id.isEmpty || id.contains(','))) {
      throw ArgumentError('Invalid playlist ID list');
    }
    await _invoke(action, {
      'ContainerID': playlistId,
      'ExpectedOrder': expectedOrder.join(','),
      argument: ids.join(','),
    });
  }

  /// Keeps the longest prefix of the requested order that already occurs in
  /// sequence. Appends and verifies the other references before deleting any
  /// originals. A lost response can mean a write succeeded; never retry it.
  Future<void> reorderPlaylistReferences(String playlistId, List<DidlItem> original, List<DidlItem> ordered) async {
    if (!canReorderReferences(playlistId, original)) {
      throw const PlaylistReferenceException(PlaylistReferenceFailure.unsupported);
    }
    final expected = {for (final entry in original) entry.id: entry.refId!};
    final order = [for (final entry in ordered) entry.id];
    if (order.toSet().length != order.length || !order.every(expected.containsKey)) {
      throw ArgumentError('The requested entries must be distinct original occurrences');
    }
    var kept = 0;
    final replaced = <String>[];
    for (final id in expected.keys) {
      if (kept < order.length && id == order[kept]) {
        kept++;
      } else {
        replaced.add(id);
      }
    }
    if (!supportsReferenceReorder(await playlistActions(), needsAppend: kept < order.length)) {
      throw const PlaylistReferenceException(PlaylistReferenceFailure.unsupported);
    }
    final container = await metadata(playlistId);
    if (container is! DidlContainer || container.id != playlistId || !container.isWritablePlaylist) {
      throw const PlaylistReferenceException(PlaylistReferenceFailure.unsupported);
    }

    Future<void> verify() async {
      final current = await playlistEntries(playlistId).toList();
      if (!canReorderReferences(playlistId, current)) {
        throw const PlaylistReferenceException(PlaylistReferenceFailure.unsupported);
      }
      final pairs = expected.entries.iterator;
      if (current.length != expected.length || !current.every((entry) =>
          pairs.moveNext() && pairs.current.key == entry.id && pairs.current.value == entry.refId)) {
        throw const PlaylistReferenceException(PlaylistReferenceFailure.stale);
      }
    }

    await verify();
    if (replaced.isEmpty) return;

    final usedIds = {'0', '-1', playlistId, ...expected.keys, ...expected.values};
    var changed = false;
    try {
      for (final id in order.skip(kept)) {
        final source = expected[id]!;
        final newId = await addToPlaylist(playlistId, source);
        changed = true;
        if (newId.trim().isEmpty || !usedIds.add(newId)) {
          throw const FormatException('Server returned an ambiguous reference ID');
        }
        expected[newId] = source;
      }
      if (changed) await verify();
      for (final id in replaced.reversed) {
        // A server can rebuild its children on deletion. Check the next ID
        // still identifies the intended reference before sending DestroyObject.
        if (id != replaced.last) {
          final target = await metadata(id);
          if (target is! DidlItem || target.id != id || target.parentId != playlistId ||
              target.restricted || target.refId != expected[id]) {
            throw const FormatException('Playlist reference changed during removal');
          }
        }
        await destroyObject(id);
        changed = true;
        expected.remove(id);
      }
      await verify();
    } on Object catch (error) {
      if (!changed && error is UpnpActionException && const {401, 713}.contains(error.code)) {
        throw PlaylistReferenceException(PlaylistReferenceFailure.unsupported, error);
      }
      throw PlaylistReferenceException(PlaylistReferenceFailure.unconfirmed, error);
    }
  }

  /// Deletes this playlist container on its originating server.
  Future<void> deletePlaylist(String playlistId) => destroyObject(playlistId);

  /// Replaces the advertised title only if it still matches the user's selection.
  Future<void> renamePlaylist(String playlistId, String currentTitle, String newTitle) async {
    // Each tag is one element of a CDS TagValueList, inside a SOAP argument.
    String tag(String name) {
      final value = xmlEscape(name).replaceAll(r'\', r'\\').replaceAll(',', r'\,');
      return '<dc:title>$value</dc:title>';
    }
    await _invoke(renamePlaylistAction, {
      'ObjectID': playlistId,
      'CurrentTagValue': tag(currentTitle),
      'NewTagValue': tag(newTitle),
    });
  }

  Future<void> destroyObject(String objectId) async {
    await _invoke(deletePlaylistAction, {'ObjectID': objectId});
  }

  Future<Map<String, String>> _invoke(String action, Map<String, Object> args) =>
      _soap.invoke(service.controlUrl, service.serviceType, action, args);

  Future<String> _writePlaylist(String action, Map<String, Object> args, String idField) async {
    final response = await _invoke(action, args);
    final id = response[idField];
    if (id == null || id.trim().isEmpty) {
      throw UpnpActionException(action, description: 'server returned no $idField');
    }
    return id;
  }

  Future<BrowseResult> _query(String action, Map<String, Object> args) async {
    final r = await _invoke(action, args);
    final xml = r['Result'] ?? '';
    return BrowseResult(
      xml.trim().isEmpty ? const [] : parseDidlLite(xml, base: service.controlUrl, serverUdn: service.deviceUdn),
      int.tryParse(r['TotalMatches'] ?? '') ?? 0,
      int.tryParse(r['UpdateID'] ?? '') ?? 0,
      numberReturned: int.tryParse(r['NumberReturned'] ?? ''),
    );
  }
}

enum TransportState {
  stopped,
  playing,
  paused,
  transitioning,
  noMediaPresent,
  unknown;

  bool get isActive => this == playing || this == paused || this == transitioning;

  static TransportState parse(String? s) => switch (s) {
        'STOPPED' => stopped,
        'PLAYING' => playing,
        'PAUSED_PLAYBACK' => paused,
        'TRANSITIONING' => transitioning,
        'NO_MEDIA_PRESENT' => noMediaPresent,
        _ => unknown,
      };
}

class PositionInfo {
  final int track;
  final Duration? duration;
  final Duration? position;
  final String? trackUri;
  final String? trackMetadata;

  const PositionInfo(
      this.track, this.duration, this.position, this.trackUri, this.trackMetadata);
}

/// AVTransport:1 client, always on instance 0.
class AVTransport {
  final SoapClient _soap;
  final UpnpService service;

  AVTransport(this._soap, this.service);

  Future<Map<String, String>> _call(String action, [Map<String, Object> args = const {}]) =>
      _soap.invoke(service.controlUrl, service.serviceType, action,
          {'InstanceID': 0, ...args});

  Future<void> setUri(Uri uri, String metadata) => _call('SetAVTransportURI',
      {'CurrentURI': uri.toString(), 'CurrentURIMetaData': metadata});

  Future<void> setNextUri(Uri? uri, String metadata) =>
      _call('SetNextAVTransportURI', {
        'NextURI': uri?.toString() ?? '',
        'NextURIMetaData': uri == null ? '' : metadata,
      });

  Future<void> play() => _call('Play', {'Speed': '1'});
  Future<void> pause() => _call('Pause');
  Future<void> stop() => _call('Stop');
  Future<void> next() => _call('Next');
  Future<void> previous() => _call('Previous');

  Future<void> seek(Duration position) =>
      _call('Seek', {'Unit': 'REL_TIME', 'Target': formatUpnpDuration(position)});

  Future<TransportState> transportState() async =>
      TransportState.parse((await _call('GetTransportInfo'))['CurrentTransportState']);

  Future<PositionInfo> positionInfo() async {
    final r = await _call('GetPositionInfo');
    return PositionInfo(
      int.tryParse(r['Track'] ?? '') ?? 0,
      parseUpnpDuration(r['TrackDuration']),
      parseUpnpDuration(r['RelTime']),
      r['TrackURI'],
      r['TrackMetaData'],
    );
  }

  /// Whether the device's action list includes SetNextAVTransportURI.
  /// Without it, gapless handover on the renderer is impossible.
  static Future<bool> supportsSetNext(UpnpService service, Future<String> Function(Uri) fetch) async {
    try {
      return (await fetch(service.scpdUrl)).contains('SetNextAVTransportURI');
    } on Object {
      return false;
    }
  }
}

/// RenderingControl:1 client (master channel volume and mute).
class RenderingControl {
  final SoapClient _soap;
  final UpnpService service;

  RenderingControl(this._soap, this.service);

  Future<Map<String, String>> _call(String action, [Map<String, Object> args = const {}]) =>
      _soap.invoke(service.controlUrl, service.serviceType, action,
          {'InstanceID': 0, 'Channel': 'Master', ...args});

  Future<int?> volume() async => int.tryParse((await _call('GetVolume'))['CurrentVolume'] ?? '');
  Future<void> setVolume(int v) => _call('SetVolume', {'DesiredVolume': v});

  /// The range the `Volume` state variable declares in a service
  /// description, or null if it declares none. Many renderers use 0 to
  /// 100, but not all: a Cambridge CXNv2 goes from 0 to 30.
  static VolumeRange? volumeRangeIn(String scpd) {
    try {
      final doc = XmlDocument.parse(scpd);
      for (final v in doc.rootElement.descendants$('stateVariable')) {
        if (v.childText('name')?.trim() != 'Volume') continue;
        final range = v.child('allowedValueRange');
        final min = int.tryParse(range?.childText('minimum')?.trim() ?? '');
        final max = int.tryParse(range?.childText('maximum')?.trim() ?? '');
        return min == null || max == null || max < min ? null : (min: min, max: max);
      }
    } on Object {
      // Unreadable; the caller falls back to 0 to 100.
    }
    return null;
  }
  Future<bool> mute() async => (await _call('GetMute'))['CurrentMute'] == '1';
  Future<void> setMute(bool m) => _call('SetMute', {'DesiredMute': m ? '1' : '0'});
}

/// ConnectionManager:1 client; only GetProtocolInfo is needed.
class ConnectionManager {
  final SoapClient _soap;
  final UpnpService service;

  ConnectionManager(this._soap, this.service);

  Future<List<ProtocolInfo>> sinkProtocols() async {
    final r = await _soap.invoke(
        service.controlUrl, service.serviceType, 'GetProtocolInfo', const {});
    return ProtocolInfo.parseList(r['Sink']);
  }
}
