import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart' show IconData, Icons;
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cache/artwork_cache.dart';
import '../playback/audio_handler.dart';
import 'car_library.dart';

/// The car library's view of the media servers the app knows.
class RegistrySource implements CarSource {
  final DeviceRegistry registry;

  RegistrySource(this.registry);

  @override
  List<CarServer> get servers => [
        for (final s in registry.servers)
          (udn: s.udn, name: s.name, via: s.via, icon: s.device.bestIcon?.url, placeholder: Icons.dns),
      ];

  @override
  Stream<void> get changes => registry.changes;

  ContentDirectory _cd(String udn) {
    final s = registry.server(udn);
    if (s == null) throw StateError('server $udn is not available');
    return s.contentDirectory;
  }

  @override
  Future<BrowseResult> browse(String udn, String objectId, {int start = 0, int count = 200}) =>
      _cd(udn).browse(objectId, start: start, count: count);

  @override
  Future<LibrarySearchResult> search(String udn, String query) {
    final s = registry.server(udn);
    if (s == null) throw StateError('server $udn is not available');
    // A car screen shows a short list.
    return s.search.search(query, maxArtists: 10, maxAlbums: 20, maxTracks: 50);
  }

  @override
  Future<List<DidlItem>> tracks(String udn, String containerId) =>
      _cd(udn).collectTracks(containerId, maxTracks: 500, maxRequests: 50);
}

/// Plays for the car: always on this phone, since the car's speakers are
/// connected to it, never on a renderer at home.
class PhonePlayer implements CarPlayer {
  final MinstrelAudioHandler handler;

  PhonePlayer(this.handler);

  @override
  CarQueue get queue => (entries: handler.entries, current: handler.playbackState.value.queueIndex);

  @override
  Stream<void> get queueChanges => Rx.merge([handler.queue, handler.playbackState]);

  @override
  Future<void> playItems(List<DidlItem> items, int start) async {
    if (!handler.output.isLocal) await handler.switchOutput(handler.localOutput);
    await handler.playItems(items, start);
  }

  @override
  Future<bool> resume({int? index}) async {
    if (handler.entries.isEmpty) return false;
    if (index != null && (index < 0 || index >= handler.entries.length)) return false;
    if (!handler.output.isLocal) {
      final selected = index == null ? null : handler.entries[index].item;
      await handler.switchOutput(handler.localOutput);
      // The phone chooses its own resources and can leave out unplayable tracks.
      if (!handler.output.isLocal || handler.entries.isEmpty) return false;
      if (index != null && handler.entries.elementAtOrNull(index)?.item != selected) return false;
    }
    if (index != null) {
      final selected = handler.entries[index];
      final pending = handler.hasPendingQueue;
      await handler.skipToQueueItem(index);
      if (!handler.output.isLocal || handler.entries.elementAtOrNull(index) != selected) return false;
      // Loading a pending queue starts playback. Seeking a paused one doesn't.
      if (pending || handler.outputState.playing) return true;
    }
    await handler.play();
    return true;
  }
}

class PrefsHistory implements CarHistoryStore {
  static const _key = 'carHistory';
  final SharedPreferences prefs;

  PrefsHistory(this.prefs);

  @override
  List<String> load() => prefs.getStringList(_key) ?? const [];

  @override
  Future<void> save(List<String> entries) => prefs.setStringList(_key, entries);
}

/// Android Auto shows artwork only from content:// URIs, which the app's
/// AlbumArtProvider serves from the same artwork cache as CarPlay.
Uri? carArt(Uri? art, {IconData? placeholder}) {
  if (placeholder == null && art?.scheme != 'http' && art?.scheme != 'https') return art;
  final source = artworkCache.carUrl(art, placeholder: placeholder);
  if (source == null) return null;
  return Uri(scheme: 'content', host: 'org.minstrelplayer.minstrel.art', path: '/art', queryParameters: {'u': '$source'});
}

MediaItem carMediaItem(CarNode n) => MediaItem(
      id: n.id,
      title: n.title,
      displayTitle: n.title,
      displaySubtitle: n.current ? ['Current', ?n.subtitle].where((s) => s.isNotEmpty).join(' · ') : n.subtitle,
      artist: n.subtitle,
      artUri: carArt(n.art, placeholder: n.placeholder),
      // Android has one flag: an entry is either a folder or playable.
      playable: n.playable && !n.browsable,
    );
