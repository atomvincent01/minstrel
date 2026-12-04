// The demo: public-domain tracks fetched into the cache on request, for a
// phone with no server of its own (a store reviewer's, typically).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/cache/cache_fetcher.dart';
import 'package:minstrel/cache/cache_store.dart';
import 'package:minstrel/cache/device_storage.dart';
import 'package:minstrel/car/cache_source.dart';
import 'package:minstrel/demo/demo_music.dart';
import 'package:minstrel_core/minstrel_core.dart';

void main() {
  test('the tracks are complete and playable here', () {
    expect(DemoMusic.tracks, hasLength(7));
    expect(DemoMusic.keys, hasLength(7));
    for (final t in DemoMusic.tracks) {
      final r = t.resources.single;
      expect(r.uri.scheme, 'https');
      expect(r.uri.host, 'archive.org');
      expect(r.size, greaterThan(0));
      expect(r.duration, greaterThan(const Duration(seconds: 30)));
      expect(t.album, isNotNull);
      expect(t.albumArt?.host, 'raw.githubusercontent.com');
      for (final sinks in [LocalSinks.android, LocalSinks.apple]) {
        expect(ResourceSelector.select(t, sinks), isNotNull, reason: t.title);
      }
    }
    expect(DemoMusic.bytes, inInclusiveRange(10 << 20, 14 << 20));
  });

  group('in the cache', () {
    late Directory root;
    late CacheStore store;
    late HomeProxy proxy;
    late CacheFetcher fetcher;
    var fetched = <Uri>[];

    setUp(() async {
      root = await Directory.systemTemp.createTemp('minstrel-demo-test');
      proxy = HomeProxy();
      await proxy.start(port: 0);
      fetched = [];
      store = CacheStore(Directory('${root.path}/cache'),
          space: () async => const StorageSpace(free: 100 * gigabyte, total: 128 * gigabyte))
        ..budget = 100 << 20;
      await store.load();
      fetcher = CacheFetcher(store, proxy,
          // Off the home network: a request is fetched all the same.
          onFreeConnection: (_) => false,
          download: (from, into) async {
            fetched.add(from);
            await into.writeAsBytes(List.filled(1000, 0));
            return true;
          });
      await fetcher.load();
    });

    tearDown(() async {
      fetcher.close();
      await proxy.close();
      await root.delete(recursive: true);
    });

    test('a request fetches every track, which then plays with no server', () async {
      fetcher.request(DemoMusic.tracks);
      await fetcher.pump();
      expect(fetched, hasLength(7));
      expect(DemoMusic.heldIn(store), 7);
      for (final t in DemoMusic.tracks) {
        final r = t.resources.single;
        final hit = store.standIn(CacheStore.keyFor(r.uri)!, r, homeReachable: false, sinks: LocalSinks.android);
        expect(hit, isNotNull, reason: t.title);
      }
    });

    test('the car lists it as music on this device', () async {
      final car = CacheSource()..attach(store);
      expect(car.servers, isEmpty);
      fetcher.request(DemoMusic.tracks);
      await fetcher.pump();
      expect(car.servers.single.name, 'On this device');
      final albums = await car.browse(CacheSource.udn, CacheSource.root);
      expect(albums.objects.map((a) => a.title),
          unorderedEquals(['Bach: Goldberg Variations', 'Chopin: Preludes, Op. 28']));
    });

    test('removing it leaves everything else, and forgets what was still to come', () async {
      final other = parseDidlLite(wrapDidlLite('<item id="1" parentID="0" restricted="1"><dc:title>Mine</dc:title>'
              '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
              '<res protocolInfo="http-get:*:audio/flac:*">http://192.168.1.9:9790/mine.flac</res></item>'))
          .whereType<DidlItem>()
          .single;
      fetcher.request([other, ...DemoMusic.tracks.take(3)]);
      await fetcher.pump();
      fetcher.request(DemoMusic.tracks.skip(3));
      fetcher.drop(DemoMusic.keys);
      await fetcher.pump();
      await DemoMusic.removeFrom(store);
      expect(DemoMusic.heldIn(store), 0);
      expect(store.entry('192.168.1.9:9790/mine.flac'), isNotNull);
      expect(fetcher.wanted.where((w) => DemoMusic.isDemo(w.key)), isEmpty);
    });
  });
}
