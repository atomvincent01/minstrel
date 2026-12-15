import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'boolean_preference.dart';
import 'cache/artwork_cache.dart';
import 'cache/background_downloads.dart';
import 'cache/cache_fetcher.dart';
import 'cache/cache_store.dart';
import 'cache/device_storage.dart';
import 'car/car_library.dart';
import 'download/save_copy.dart';
import 'car/cache_source.dart';
import 'car/car_services.dart';
import 'car/carplay.dart';
import 'demo/demo_music.dart';
import 'homes.dart';
import 'playback/audio_handler.dart';
import 'playback/output.dart';
import 'playback/relay.dart';
import 'playback/renderer_output.dart';
import 'playback/renderer_recovery.dart';

typedef LastPlaylistDestination = ({List<String> path, String playlist, String playlistTitle});

extension PlaylistDestinationPath on PlaylistDestination {
  // Keep each folder ID next to its title, including read-only ancestors.
  List<String> get folderPath => [
    for (final part in [...ancestors, folder]) ...[part.id, part.title],
  ];
}

mixin AppPreferences {
  SharedPreferences get prefs;

  late final serverPlaylists = BoolPreference(prefs, 'editServerPlaylists');
  late final albumDetails = BoolPreference(prefs, 'showAlbumDetails', defaultValue: true);
  late final trackDetails = TrackDetailsPreference(prefs);
  late final trackArtwork = BoolPreference(prefs, 'showTrackArtwork');
  late final playFromHereOnTap = BoolPreference(prefs, 'playFromHereOnTap');
  late final shuffleAndRepeat = BoolPreference(prefs, 'shuffleAndRepeat');
  late final preloadCellular = BoolPreference(prefs, 'preloadCellular');
  late final parallelDownloads = BoolPreference(prefs, 'parallelDownloads');
  late final backgroundDownloads = BoolPreference(prefs, 'backgroundDownloads');

  // Use the short side so rotating a phone does not change its default.
  BoolPreference? _largerMiniPlayer;
  BoolPreference largerMiniPlayer(BuildContext context) => _largerMiniPlayer ??= BoolPreference(
        prefs, 'largerMiniPlayer', defaultValue: MediaQuery.sizeOf(context).shortestSide >= 600,
      );

  /// Offer the demo music even with servers of one's own, and keep it: for
  /// trying the app, or testing it, at home. Hidden behind taps on the
  /// version in Settings.
  late final demoAlways = BoolPreference(prefs, 'demoAlways');

  String _playlistDestinationKey(MediaServer server) =>
      'playlistDestinationPath.${Uri.encodeComponent(server.homeId ?? '')}/${Uri.encodeComponent(server.udn)}';

  LastPlaylistDestination? lastPlaylistDestination(MediaServer server) {
    final value = prefs.get(_playlistDestinationKey(server));
    if (value is! List || value.length < 4 || value.length.isOdd ||
        value.any((part) => part is! String || part.isEmpty)) {
      return null;
    }
    final [playlist, playlistTitle, ...path] = value.cast<String>();
    return (path: path, playlist: playlist, playlistTitle: playlistTitle);
  }

  Future<void> rememberPlaylistDestination(MediaServer server, PlaylistDestination destination,
      String playlist, String playlistTitle) async {
    try {
      final saved = await prefs.setStringList(_playlistDestinationKey(server),
          [playlist, playlistTitle, ...destination.folderPath]);
      if (!saved) debugPrint('Could not remember the playlist destination.');
    } on Object catch (error) {
      debugPrint('Could not remember the playlist destination: $error');
    }
  }
}

/// App-wide singletons, created once in main().
class AppServices with AppPreferences {
  static late final AppServices instance;

  final http.Client http_;
  final DeviceRegistry registry;
  final MinstrelAudioHandler player;
  late final rendererRecovery = RendererRecovery(registry, player);
  @override
  final SharedPreferences prefs;
  final Homes homes;
  final CarLibrary car;

  /// Permission for players on the network the phone is on to fetch home
  /// tracks through it.
  final Relay relay;

  /// Music kept on this device, and the fetch that fills it. Set up in
  /// [_startCache], which needs the application support directory.
  late final CacheStore cache;

  /// The car's view of [cache], wired up before the store exists.
  late final CacheSource carCache;
  late final CacheFetcher cacheFetcher;
  late final _downloadTime = BackgroundDownloads();

  AppServices._(this.http_, this.registry, this.player, this.prefs, this.homes, this.car)
      : relay = Relay(homes.proxy);

  static const _manualKey = 'manualDevices';
  static const _rememberedKey = 'rememberedDevices';
  static const _qualityKey = 'quality';
  static const _compressionKey = 'awayCompression';
  static const _volumeOffKey = 'volumeOff';
  static const _cacheOnKey = 'cacheEnabled';
  static const _cacheBudgetKey = 'cacheBudget';
  static const _preloadKey = 'preloadTracks';
  static const _preloadNetwork = EventChannel('org.minstrelplayer/preloadNetwork');
  static const _multicast = MethodChannel('org.minstrelplayer/multicast');

  /// Now Playing reads the same file as browsing and offline playback.
  static Future<String?> artworkFile(Uri uri) async {
    final cache = artworkCache;
    final store = cache.store;
    if (store == null) return null;
    await cache.keep(uri);
    return store.artworkPath(uri);
  }

  static Future<void> init() async {
    final client = http.Client();
    // Music playback: keeps playing in the background and with the screen
    // locked, and shows Now Playing controls.
    await (await AudioSession.instance).configure(const AudioSessionConfiguration.music());
    final player = await AudioService.init(
      builder: MinstrelAudioHandler.new,
      artworkFile: artworkFile,
      queueArtwork: Platform.isAndroid ? carArt : null,
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'org.minstrelplayer.playback',
        androidNotificationChannelName: 'Playback',
        androidNotificationIcon: 'drawable/ic_stat_minstrel',
        androidStopForegroundOnPause: false,
        // Android Auto: searchable, lists with artwork.
        androidBrowsableRootExtras: {
          'android.media.browse.SEARCH_SUPPORTED': true,
          AndroidContentStyle.supportedKey: true,
          AndroidContentStyle.browsableHintKey: AndroidContentStyle.listItemHintValue,
          AndroidContentStyle.playableHintKey: AndroidContentStyle.listItemHintValue,
        },
      ),
    );
    final prefs = await SharedPreferences.getInstance();
    RendererOutput.volumeOff.value = {...?prefs.getStringList(_volumeOffKey)};
    player.preference = QualityPreference.values
            .where((q) => q.name == prefs.getString(_qualityKey))
            .firstOrNull ??
        QualityPreference.best;
    final registry = DeviceRegistry(client)
      ..remember([for (final l in prefs.getStringList(_rememberedKey) ?? const <String>[]) Uri.parse(l)])
      ..onRemembered = (locations) =>
          unawaited(prefs.setStringList(_rememberedKey, [for (final l in locations) l.toString()]));
    // What is held on this device joins the servers in the car's menus; the
    // store itself arrives later, in _startCache.
    final carCache = CacheSource();
    final car = CarLibrary(
        MergedSource(RegistrySource(registry), carCache), PhonePlayer(player), PrefsHistory(prefs));
    player.attachCar(car);
    instance = AppServices._(client, registry, player, prefs, await Homes.start(registry), car);
    car.playFromHereOnTap = instance.playFromHereOnTap;
    instance.carCache = carCache;
    instance.homes.proxy.compression = prefs.getString(_compressionKey);
    player.relay = instance.relay;
    // Coming back to the app may mean a new network: home Wi-Fi, cellular.
    AppLifecycleListener(onResume: () async {
      // iOS may have taken back the sockets while the app was suspended.
      unawaited(Platform.isIOS ? instance.registry.reopen() : instance.registry.refresh());
      instance.rendererRecovery.resumed();
      // The network may have changed meanwhile: on arriving home, use the
      // home address rather than going out and back in.
      instance.homes.proxy.recheck();
      // Permission to relay belongs to one network; coming back may be on
      // another.
      unawaited(instance.relay.recheck());
      await instance.homes.proxy.revive();
      unawaited(instance.homes.refreshAll());
    });
    await instance._startCache();
    await instance._startModes();
    // The queue first: a car may be asking for it while discovery waits
    // on servers that are out of reach.
    final snapshot = await instance._restoreQueue();
    instance.registry.changes.listen((_) => unawaited(instance.relay.recheck()));
    final mobile = Platform.isIOS || Platform.isAndroid;
    instance.rendererRecovery.start(
      prefs,
      snapshot: snapshot,
      useProfiles: mobile,
      carConnection: mobile
          ? const EventChannel('org.minstrelplayer/carConnection').receiveBroadcastStream().cast<bool>()
          : null,
    );
    if (Platform.isIOS) unawaited(CarPlayBridge(car, player, instance.shuffleAndRepeat).start());
    await instance._startDiscovery();
  }

  static const _repeatKey = 'repeatMode';
  static const _shuffledKey = 'shuffled';

  /// Shuffle and repeat as left last time, when offered at all; before
  /// the queue comes back, which a shuffled queue's order depends on.
  Future<void> _startModes() async {
    await player.offerModes(shuffleAndRepeat.value);
    player.restoreModes(
      QueueRepeat.values.where((m) => m.name == prefs.getString(_repeatKey)).firstOrNull ?? QueueRepeat.off,
      prefs.getBool(_shuffledKey) ?? false,
    );
    player.onModes = (repeat, shuffled) {
      unawaited(prefs.setString(_repeatKey, repeat.name));
      unawaited(prefs.setBool(_shuffledKey, shuffled));
    };
    shuffleAndRepeat.addListener(() => unawaited(player.offerModes(shuffleAndRepeat.value)));
  }

  /// Sets up the offline cache and starts filling it.
  Future<void> _startCache() async {
    // Application Support, not a caches directory: both platforms empty
    // those under pressure, which would throw away pinned music. The name
    // is also in the Android backup rules, which leave it out of backups.
    final dir = Directory('${(await getApplicationSupportDirectory()).path}/music-cache');
    cache = CacheStore(dir)..enabled = prefs.getBool(_cacheOnKey) ?? true;
    final saved = prefs.getInt(_cacheBudgetKey);
    // A tenth of the free space, the first time the app is run here.
    cache.budget = saved ?? CacheStore.defaultBudget(await DeviceStorage.space());
    if (saved == null) await prefs.setInt(_cacheBudgetKey, cache.budget);
    await cache.load();
    carCache.attach(cache);
    await DeviceStorage.excludeFromBackup(dir.path);

    // A film saved last time may still be sitting in the cache directory,
    // along with the copy the share sheet was handed.
    unawaited(cleanSaveScratch());

    artworkCache = ArtworkCache(
      store: cache,
      proxy: homes.proxy,
      resolveHome: (uri) {
        final id = uri.pathSegments.elementAtOrNull(1);
        return homes.homes.any((h) => h.id == id) ? homes.proxy.rehome(uri) : null;
      },
    );
    cacheFetcher = CacheFetcher(cache, homes.proxy,
        background: _downloadTime,
        keepArtwork: artworkCache.keep,
        directoryFor: (home, udn) =>
            registry.homeServers(home).where((s) => s.udn == udn).firstOrNull?.contentDirectory);
    await cacheFetcher.load();
    player.onPlayed = (e) => cacheFetcher.notePlayed(e.item, e.resource);
    player.localOutput.sourceFor = _playFrom;
    player.localOutput.cacheFetcher = cacheFetcher;
    cache.playingKey = () {
      final uri = player.localOutput.cachedOrigin;
      return uri == null ? null : CacheStore.keyFor(uri);
    };
    player.outputListenable.addListener(_configurePreload);
    preloadCellular.addListener(_configurePreload);
    parallelDownloads.addListener(_setParallelDownloads);
    backgroundDownloads.addListener(_updateDownloadTime);
    cacheFetcher.addListener(_updateDownloadTime);
    player.localOutput.states.map((s) => s.playing).distinct().listen((_) => _updateDownloadTime());
    _downloadTime.addListener(() {
      if (!_downloadTime.value && !player.localOutput.state.playing) cacheFetcher.preload(const []);
    });
    _configurePreload();
    player.copyForRenderer = _copyForRenderer;
    homes.proxy.localCopies = (name) {
      final held = cache.byFile(name);
      return held == null
          ? null
          : LocalCopy(cache.fileOf(held), held.resource.mimeType,
              source: held.resource.uri);
    };
    // Arriving home is what gives the fetch its chance; losing a network is
    // what makes part of the queue unplayable.
    homes.proxy.changes.listen((_) {
      unawaited(cacheFetcher.pump());
      _pruneQueueSoon();
    });
    registry.changes.listen((_) => _pruneQueueSoon());
    AppLifecycleListener(
      onResume: () {
        _downloadTime.resumed();
        _updateDownloadTime();
        unawaited(cacheFetcher.pump());
        _pruneQueueSoon();
      },
      onHide: () {
        cache.flushArtwork();
        _updateDownloadTime();
      },
      onDetach: cache.flushArtwork,
    );
    unawaited(cacheFetcher.pump());

    // The demo is for when there is nothing else; once there is, it goes.
    registry.changes.listen((_) => _retireDemoSoon());
    homes.addListener(_retireDemoSoon);
    demoAlways.addListener(_retireDemoSoon);
    _retireDemoSoon();
  }

  /// A server or home of one's own: found on the network, paired, or added
  /// by address. Until there is one, the servers page offers [DemoMusic].
  bool get hasOwnMusic =>
      registry.servers.isNotEmpty || homes.homes.isNotEmpty || manualDevices.isNotEmpty;

  /// Whether the servers page offers [DemoMusic].
  bool get offersDemo => demoAlways.value || !hasOwnMusic;

  Timer? _demoTimer;

  /// Removes the demo once there is music of one's own, after a while: a
  /// server glimpsed for a moment on some network is no reason to take away
  /// what somebody is trying the app with. Not while the queue holds demo
  /// tracks either; the next change tries again.
  void _retireDemoSoon() {
    if (offersDemo) {
      _demoTimer?.cancel();
      _demoTimer = null;
      return;
    }
    _demoTimer ??= Timer(const Duration(seconds: 30), () async {
      _demoTimer = null;
      if (offersDemo) return;
      final playing = player.entries.any((e) => DemoMusic.isDemo(CacheStore.keyFor(e.resource.uri) ?? ''));
      if (playing) return;
      cacheFetcher.drop(DemoMusic.keys);
      await DemoMusic.removeFrom(cache);
    });
  }

  /// Where to fetch a queued track's bytes on this device.
  ///
  /// With preloading enabled, reuse any playable copy before contacting
  /// the server. Other outputs keep their existing quality preference.
  DidlResource _playFrom(QueueEntry e) {
    final uri = e.resource.uri;
    final key = CacheStore.keyFor(uri);
    if (key == null) return e.resource; // a relay URL, or already a cached file
    final (onThisNetwork: near, reachable: up) = _sourceState(uri);
    final preloading = player.localOutput.preloadClient != null;
    if (near && up && !preloading) return e.resource;
    final hit = cache.standIn(key, cacheFetcher.playbackQuality(e.resource),
        homeReachable: up, preferCached: preloading,
        sinks: Platform.isAndroid ? LocalSinks.android : LocalSinks.apple);
    if (hit == null) return e.resource;
    cache.touch(key);
    return hit.resource.withUri(cache.fileOf(hit).uri);
  }

  int get preloadTracks => (prefs.getInt(_preloadKey) ?? 0).clamp(0, 3);

  Future<void> setPreloadTracks(int count) async {
    await prefs.setInt(_preloadKey, count.clamp(0, 3));
    _configurePreload();
  }

  StreamSubscription<List<QueueEntry>>? _preloading;

  void _setParallelDownloads() {
    cacheFetcher.parallelDownloads = parallelDownloads.value && player.localOutput.preloadClient != null &&
        player.output.isLocal;
  }

  void _updateDownloadTime() {
    _downloadTime.setRoute(
      paused: player.output.isLocal && !player.localOutput.state.playing &&
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed && cacheFetcher.allowPreload,
      cellular: preloadCellular.value,
    );
    _downloadTime.update(
      enabled: backgroundDownloads.value && cache.enabled && cache.budget > 0,
      hasWork: cacheFetcher.hasWorkInFlight,
    );
  }

  /// Follow the actual device network. A direct URL, a reachable home
  /// or a VPN alone cannot tell us whether this transfer uses mobile data.
  void _configurePreload() {
    unawaited(_preloading?.cancel());
    _preloading = null;
    cacheFetcher.allowPreload = false;
    cacheFetcher.preload(const []);
    final local = player.localOutput;
    final count = preloadTracks;
    final enabled = count > 0 && cache.enabled && cache.budget > 0 && (Platform.isIOS || Platform.isAndroid);
    local.preloadClient = enabled ? http_ : null;
    _setParallelDownloads();
    _updateDownloadTime();
    cacheFetcher.preloadCellular = enabled && player.output.isLocal && preloadCellular.value;
    if (!enabled || !player.output.isLocal) {
      cacheFetcher.current(null);
      return;
    }
    _preloading = preloadOnNetwork(
      local.upcoming(count, background: _downloadTime),
      _preloadNetwork.receiveBroadcastStream(),
      cellular: preloadCellular.value,
      onPermission: (allowed) => cacheFetcher.allowPreload = allowed,
    ).listen((entries) {
      if (cacheFetcher.allowPreload) {
        cacheFetcher.preload(local.state.playing || _downloadTime.value ? entries : const []);
      }
    }, onError: (Object _) => cacheFetcher.preload(const []));
  }

  @visibleForTesting
  static Stream<List<QueueEntry>> preloadOnNetwork(
    Stream<List<QueueEntry>> upcoming,
    Stream<dynamic> network, {
    required bool cellular,
    void Function(bool)? onPermission,
  }) {
    final permission = network.onErrorReturn('offline').map((connection) =>
        connection == 'wifi' || (cellular && connection == 'cellular'));
    return Rx.combineLatest2(upcoming, permission, (List<QueueEntry> entries, bool allowed) {
      onPermission?.call(allowed);
      return allowed ? entries : const <QueueEntry>[];
    });
  }

  /// Where a track's server is: on this network, and answering at all.
  ///
  /// A server behind a launchpad is judged by the launchpad's connection. A
  /// server named directly is judged by whether discovery can still see it,
  /// which is the only way to tell a server that is off — or a network we
  /// have left — from one that is simply slow.
  ({bool onThisNetwork, bool reachable}) _sourceState(Uri uri) {
    if (HomeProxy.isHomeUrl(uri)) {
      final seg = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      final status = homes.proxy.status(seg.length > 1 ? seg[1] : '');
      final up = status.state == HomeState.connected;
      return (onThisNetwork: up && status.atHome, reachable: up);
    }
    final here = registry.servers
        .any((s) => s.device.location.authority == uri.authority);
    return (onThisNetwork: here, reachable: here);
  }

  Timer? _pruneTimer;

  /// Drops queued tracks that have become unreachable, once things settle.
  ///
  /// The wait matters more than it looks. On starting, and for a while
  /// after joining a network, discovery has found nothing yet and every
  /// track would look unreachable; pruning then would throw away the queue
  /// that had just been restored. Any further change starts the wait again,
  /// so a network coming up cancels it rather than racing it.
  void _pruneQueueSoon() {
    _pruneTimer?.cancel();
    _pruneTimer = Timer(const Duration(seconds: 45), () async {
      _pruneTimer = null;
      if (player.entries.isEmpty) return;
      // Restored queues can be paused for longer than the discovery grace
      // period. Keep the upcoming tracks until their server returns.
      if (player.output.isLocal && player.localOutput.preloadClient != null) return;
      await player.pruneQueue(_reachableNow);
    });
  }

  /// Whether a queued track can be got at from here at all: its server
  /// answers, or a copy is held on this device.
  ///
  /// Formats don't come into it — that is the output's business, and
  /// resolving the queue reports it separately.
  bool _reachableNow(QueueEntry e) {
    final uri = e.resource.uri;
    if (_sourceState(uri).reachable) return true;
    final key = CacheStore.keyFor(uri);
    // A relay URL is one we minted for a player on some other network;
    // nothing here can judge it, so it is left alone.
    if (key == null) return true;
    return cache.entry(key) != null;
  }

  /// What to hand a renderer for a track whose server it cannot reach:
  /// a copy held here, served through the relay.
  ///
  /// Only when the server is out of our reach too. While it answers, the
  /// renderer is sent to it — directly on this network, or relayed from
  /// home as before — because that is the full-quality copy.
  DidlResource? _copyForRenderer(DidlResource wanted, List<ProtocolInfo> sinks) {
    final key = CacheStore.keyFor(wanted.uri);
    if (key == null) return null;
    final (onThisNetwork: near, reachable: up) = _sourceState(wanted.uri);
    if (near && up) return null;
    final hit = cache.standIn(key, wanted, homeReachable: up, sinks: sinks);
    if (hit == null) return null;
    // Needs the relay open; without permission this falls back to the home
    // route, which asks for it.
    final via = homes.proxy.relayForCopy(hit.file);
    if (via == null) return null;
    cache.touch(key);
    return hit.resource.withUri(via);
  }

  /// Keeps [items] on this device whether or not they are played, for a
  /// flight or a drive out of signal.
  ({int queued, int waiting, int held, int unplayable}) download(
    Iterable<DidlItem> items, {
    bool pin = false,
  }) =>
      cacheFetcher.request(items, pin: pin);

  /// Turning off music storage empties the store. Subsequent browsing
  /// can still keep artwork within the smaller allowance.
  Future<void> setCacheEnabled(bool on) async {
    cache.enabled = on;
    _configurePreload();
    await prefs.setBool(_cacheOnKey, on);
    if (on) {
      await cache.trim();
      unawaited(cacheFetcher.pump());
    } else {
      await cacheFetcher.forget();
      await cache.clear();
    }
  }

  Future<void> setCacheBudget(int bytes) async {
    cache.budget = bytes;
    _configurePreload();
    await prefs.setInt(_cacheBudgetKey, bytes);
    await cache.trim();
    unawaited(cacheFetcher.pump());
  }

  /// A missing or unreadable queue must not prevent restoring the output.
  Future<QueueSnapshot?> _restoreQueue() async {
    final file = File('${(await getApplicationSupportDirectory()).path}/queue.json');
    player.onSnapshot = (snap) {
      file.writeAsString(snap.encode(includeServerUdn: serverPlaylists.value || cache.enabled)).catchError((Object _) => file);
    };
    // iOS may kill a suspended app without warning, so save on the way out.
    AppLifecycleListener(onHide: player.saveNow, onDetach: player.saveNow);
    try {
      final snap = await file.exists() ? QueueSnapshot.decode(await file.readAsString()) : null;
      return snap == null ? null : _rehomed(snap);
    } on Object {
      return null;
    }
  }

  /// Tracks from a paired home go through the local proxy, whose port may
  /// differ from the last run.
  QueueSnapshot _rehomed(QueueSnapshot snap) => QueueSnapshot(
        outputId: snap.outputId,
        index: snap.index,
        position: snap.position,
        awaitingPlay: snap.awaitingPlay,
        followingRendererQueue: snap.followingRendererQueue,
        unshuffled: snap.unshuffled,
        entries: [
          for (final e in snap.entries) QueueEntry(e.item, e.resource.withUri(homes.proxy.rehome(e.resource.uri))),
        ],
      );

  Future<void> _startDiscovery() async {
    if (Platform.isAndroid) {
      // Android drops multicast packets unless an app holds a MulticastLock.
      try {
        await _multicast.invokeMethod('acquire');
      } on PlatformException {
        // Search responses are unicast and still arrive without it.
      }
    }
    await registry.start();
    for (final url in manualDevices) {
      try {
        await registry.addManual(Uri.parse(url));
      } on Object {
        // Unreachable right now (VPN down, server off); kept for later.
      }
    }
  }

  Future<void> setQualityPreference(QualityPreference q) async {
    player.preference = q;
    await prefs.setString(_qualityKey, q.name);
  }

  /// The compression to ask launchpads for when playing from home away
  /// from it (`aac-192` and so on), or null for the original files.
  String? get compression => homes.proxy.compression;

  Future<void> setCompression(String? profile) async {
    homes.proxy.compression = profile;
    if (profile == null) {
      await prefs.remove(_compressionKey);
    } else {
      await prefs.setString(_compressionKey, profile);
    }
  }

  List<String> get manualDevices => prefs.getStringList(_manualKey) ?? const [];

  Future<void> addManualDevice(Uri location) async {
    await registry.addManual(location);
    final list = {...manualDevices, location.toString()}.toList();
    await prefs.setStringList(_manualKey, list);
  }

  Future<void> removeManualDevice(Uri location) async {
    registry.removeManual(location);
    await prefs.setStringList(
        _manualKey, manualDevices.where((u) => u != location.toString()).toList());
  }

  /// Whether Minstrel shows and changes this renderer's volume. Off suits a
  /// renderer at a fixed level, so nothing changes it by accident.
  bool volumeControl(String udn) => !RendererOutput.volumeOff.value.contains(udn);

  Future<void> setVolumeControl(String udn, bool on) async {
    final off = {...RendererOutput.volumeOff.value};
    on ? off.remove(udn) : off.add(udn);
    await prefs.setStringList(_volumeOffKey, off.toList()..sort());
    RendererOutput.volumeOff.value = off;
  }

  /// Output for a given id: `local` or a renderer UDN.
  Output? outputFor(String id) {
    if (id == 'local') return player.localOutput;
    final r = registry.renderer(id);
    if (id == player.output.id && r?.strategy != QueueStrategy.wiim) return player.output;
    return r == null ? null : RendererOutput(r);
  }
}
