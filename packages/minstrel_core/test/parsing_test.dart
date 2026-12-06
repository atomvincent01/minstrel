import 'dart:io';

import 'package:minstrel_core/minstrel_core.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

String fixture(String name) => File('test/fixtures/$name').readAsStringSync();

/// Extracts the DIDL-Lite string from a Browse SOAP response.
String didlFromEnvelope(String envelope) => XmlDocument.parse(envelope)
    .descendantElements
    .firstWhere((e) => e.name.local == 'Result')
    .innerText;

void main() {
  group('device description', () {
    test('MinimServer', () {
      final loc = Uri.parse('http://192.168.1.9:9791/x/Upnp/device.xml');
      final devices = UpnpDevice.parseAll(fixture('minimserver-device.xml'), loc);
      expect(devices, hasLength(1));
      final d = devices.single;
      expect(d.isMediaServer, isTrue);
      expect(d.friendlyName, 'MinimServer[minim]');
      expect(d.service('ContentDirectory')!.controlUrl.toString(),
          'http://192.168.1.9:9791/f6417dbf-cc85-4560-aa2e-72bbc55f770e/upnp.org-ContentDirectory-1/control');
      expect(d.bestIcon!.width, 120);
      expect(d.bestIcon!.mimeType, 'image/png');
    });

    test('Cambridge CXNv2 renderer', () {
      final loc = Uri.parse('http://192.168.1.178:8050/x/description.xml');
      final d = UpnpDevice.parseAll(fixture('cxnv2-device.xml'), loc).single;
      expect(d.isMediaRenderer, isTrue);
      expect(d.service('AVTransport'), isNotNull);
      expect(d.service('RenderingControl'), isNotNull);
      expect(d.service('ConnectionManager'), isNotNull);
    });
  });

  _videoSinkTests();

  group('DIDL-Lite', () {
    test('MinimServer root containers', () {
      final objs = parseDidlLite(didlFromEnvelope(fixture('minimserver-browse-root.xml')));
      expect(objs, everyElement(isA<DidlContainer>()));
      expect(objs.map((o) => o.title), containsAll(['Composer', 'Artist', 'Recently Added']));
      expect(objs.first.albumArt!.host, '192.168.1.9');
    });

    test('classical item with composer role and FLAC resource', () {
      final objs = parseDidlLite(didlFromEnvelope(fixture('minimserver-browse-items.xml')));
      final item = objs.whereType<DidlItem>().first;
      expect(item.title, 'Piano Sonata, Op. 1 - Allegro Moderato [Live]');
      expect(item.composer, 'Alban Berg');
      expect(item.performer, 'Shura Cherkassky');
      expect(item.trackNumber, 6);
      expect(item.isAudio, isTrue);
      final res = item.resources.single;
      expect(res.mimeType, 'audio/flac');
      expect(res.isLossless, isTrue);
      expect(res.formatLabel, 'FLAC 16/44.1');
      expect(res.duration, const Duration(minutes: 10, seconds: 23, milliseconds: 960));
      expect(res.uri.path, contains('Piano*20Sonata'));
    });

    test('item metadata round-trips as standalone DIDL-Lite', () {
      final item = parseDidlLite(didlFromEnvelope(fixture('minimserver-browse-items.xml')))
          .whereType<DidlItem>()
          .first;
      final again = parseDidlLite(item.toDidlLite()).single as DidlItem;
      expect(again.id, item.id);
      expect(again.composer, 'Alban Berg');
      expect(again.resources.single.uri, item.resources.single.uri);
    });

    test('metadata for a relayed track names the URL the player was given', () {
      final item = parseDidlLite(didlFromEnvelope(fixture('minimserver-browse-items.xml')))
          .whereType<DidlItem>()
          .first;
      final original = item.resources.single;
      final relay = Uri.parse('http://192.168.7.22:51000/r/tok/h/abc/u/192.168.1.9:9790/a.flac');
      final entry = QueueEntry(item, original.withUri(relay));
      final sent = parseDidlLite(entry.didl).single as DidlItem;
      // The URI and the metadata have to agree: players such as HEOS ones
      // read the <res> rather than what SetAVTransportURI handed them.
      expect(sent.resources.single.uri, relay);
      expect(sent.resources, hasLength(1), reason: 'the loopback one is gone');
      expect(sent.resources.single.mimeType, 'audio/flac', reason: 'same format, other route');
      expect(sent.resources.single.duration, original.duration);
      // The relayed stream is the same file, so everything a player uses to
      // decide whether it can decode it has to survive the rewrite. HEOS
      // players refuse a <res> that has lost them.
      expect(sent.resources.single.size, original.size);
      expect(sent.resources.single.bitrate, original.bitrate);
      expect(sent.resources.single.sampleFrequency, original.sampleFrequency);
      expect(sent.resources.single.bitsPerSample, original.bitsPerSample);
      expect(sent.resources.single.channels, original.channels);
      // Everything else is untouched.
      expect(sent.composer, 'Alban Berg');
      expect(sent.title, item.title);
      expect(sent.trackNumber, 6);
    });

    const home = 'http://127.0.0.1:47380/h/abc';
    const origin = '192.168.1.126:7445';
    const source = '$home/u/$origin';
    const albumCover = 'm/art.sig/a/cover%2B1?size=300&v=1';
    const largeCover = 'm/art.sig/a/cover%2B1?size=800&v=1';
    final direct = Uri.parse('http://$origin/');
    final relayed = Uri.parse('http://192.168.7.22:51000/r/tok/h/abc/u/$origin/');

    DidlItem homeTrackWithCovers(List<String> covers) {
      final artwork = covers.map((uri) =>
          '<upnp:albumArtURI dlna:profileID="JPEG_TN">${XmlText(uri).toXmlString()}</upnp:albumArtURI>').join();
      return parseDidlLite(wrapDidlLite(
        '<item id="track/1" parentID="album/2"><dc:title>T</dc:title>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class>$artwork'
        '<res protocolInfo="http-get:*:audio/flac:*" size="1000" duration="0:02:05.000">'
        '$source/m/tok.sig/s/1</res></item>',
      )).single as DidlItem;
    }

    for (final (label, route) in [('directly', direct), ('over the relay', relayed)]) {
      test('renderer fetches both the home track and its artwork $label', () {
        final item = homeTrackWithCovers(['$source/$albumCover', '$source/$largeCover']);
        final resource = item.resources.single.withUri(route.resolve('m/tok.sig/s/1'));
        final entry = QueueEntry(item, resource);
        final sent = parseDidlLite(entry.didl).single as DidlItem;
        expect(sent.resources.single.uri, resource.uri);
        expect(sent.resources.single.size, 1000);
        expect(sent.albumArt, route.resolve(albumCover));
        expect(sent.additionalAlbumArt, [route.resolve(largeCover)]);
        expect(entry.didl, contains('dlna:profileID="JPEG_TN"'));
        expect(entry.relayedArtwork, route == relayed ? [sent.albumArt, ...sent.additionalAlbumArt] : []);
        expect(item.albumArt, Uri.parse('$source/$albumCover'), reason: 'the phone keeps its own route');
        expect((parseDidlLite(item.toDidlLite()).single as DidlItem).albumArt, item.albumArt);
        final snapshot = QueueSnapshot(outputId: 'renderer', entries: [entry], index: 0, position: Duration.zero);
        final restored = QueueSnapshot.decode(snapshot.encode())!.entries.single;
        expect(restored.didl, entry.didl, reason: 'restoring the queue keeps both covers');
      });
    }

    test('artwork cannot open another home, origin or Launchpad API to the renderer', () {
      for (final cover in [
        'http://127.0.0.1:47380/h/other/u/$origin/$albumCover',
        '$home/u/192.168.1.99:7445/$albumCover',
        '$home/api/info',
      ]) {
        final item = homeTrackWithCovers([cover]);
        final entry = QueueEntry(item, item.resources.single.withUri(relayed.resolve('m/tok.sig/s/1')));
        expect((parseDidlLite(entry.didl).single as DidlItem).albumArt, isNull, reason: cover);
        expect(entry.relayedArtwork, isEmpty, reason: cover);
      }
    });

    test('a cached copy grants artwork only for its selected source', () {
      final item = homeTrackWithCovers(['$source/$albumCover']);
      final original = item.resources.single;
      final copy = original.withUri(relayed.resolve('/r/tok/c/track.flac'));
      final selected = QueueEntry(item, copy, copiedFrom: original.uri);
      expect(selected.relayedArtwork, [relayed.resolve(albumCover)]);
      for (final other in [null, Uri.parse('http://127.0.0.1:47380/h/other/u/$origin/a.flac')]) {
        final unverified = QueueEntry(item, copy, copiedFrom: other);
        expect(unverified.relayedArtwork, isEmpty);
        expect((parseDidlLite(unverified.didl).single as DidlItem).albumArt, isNull);
      }
    });

    test('metadata for a track the player fetches itself is passed through', () {
      final item = parseDidlLite(didlFromEnvelope(fixture('minimserver-browse-items.xml')))
          .whereType<DidlItem>()
          .first;
      final entry = QueueEntry(item, item.resources.single);
      expect(entry.didl, item.toDidlLite(), reason: 'no rewriting where none is needed');
    });

    test('direct Gerbera artwork names the browse server in renderer metadata', () {
      final base = Uri.parse('http://192.168.1.9:49152/upnp/control/ContentDirectory');
      const cover = '/content/media/object_id/42/res_id/1/image.jpg';
      for (final advertised in [base.resolve(cover).toString(), cover]) {
        final item = parseDidlLite(wrapDidlLite(
          '<item id="42" parentID="1"><dc:title>Track</dc:title>'
          '<upnp:albumArtURI dlna:profileID="JPEG_TN">$advertised</upnp:albumArtURI>'
          '<res protocolInfo="http-get:*:audio/flac:*">http://192.168.1.9:49152/track.flac</res></item>',
        ), base: base).single as DidlItem;
        final entry = QueueEntry(item, item.resources.single);
        final sent = parseDidlLite(entry.didl).single as DidlItem;
        expect(sent.albumArt, base.resolve(cover));
        expect(sent.resources.single.uri, item.resources.single.uri);
        expect(entry.didl, contains('dlna:profileID="JPEG_TN"'));
      }
    });

    test('tags without a field of their own are kept for display', () {
      const xml = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
          'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
          '<item id="1" parentID="0"><dc:title>T</dc:title><upnp:artist>A</upnp:artist>'
          '<upnp:albumArtist role="AlbumArtist">B</upnp:albumArtist><dc:description>Live, 1993</dc:description>'
          '<upnp:class>object.item.audioItem.musicTrack</upnp:class><upnp:rating> </upnp:rating></item>'
          '</DIDL-Lite>';
      final item = parseDidlLite(xml).single;
      expect(item.otherTags, [
        (name: 'albumArtist', role: 'AlbumArtist', value: 'B'),
        (name: 'description', role: null, value: 'Live, 1993'),
      ]);
    });

    test('vendor namespace declared on the root survives extraction', () {
      const xml = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
          'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:pv="http://www.pv.com/pvns/">'
          '<item id="1" parentID="0"><dc:title>T</dc:title><pv:extension>x</pv:extension></item>'
          '</DIDL-Lite>';
      final item = parseDidlLite(xml).single as DidlItem;
      expect(() => XmlDocument.parse(item.toDidlLite()), returnsNormally);
    });
  });

  group('protocolInfo and resource selection', () {
    final cxnSinks = ProtocolInfo.parseList(XmlDocument.parse(fixture('cxnv2-protocolinfo.xml'))
        .descendantElements
        .firstWhere((e) => e.name.local == 'Sink')
        .innerText);

    DidlResource res(String protocolInfo, {int? bitrate, int? rate, int? bits}) =>
        DidlResource(
          uri: Uri.parse('http://s/$protocolInfo'),
          protocolInfo: ProtocolInfo.parse(protocolInfo),
          bitrate: bitrate,
          sampleFrequency: rate,
          bitsPerSample: bits,
        );

    DidlItem item(List<DidlResource> resources) => DidlItem(
          id: '1', parentId: '0', title: 't', upnpClass: 'object.item.audioItem.musicTrack',
          artists: const [], creators: const [], album: null, genre: null, date: null,
          albumArt: null, rawXml: '<item/>', resources: resources, trackNumber: null);

    test('aliases match: audio/x-flac resource on an audio/flac sink', () {
      expect(ProtocolInfo.parse('http-get:*:audio/x-flac:*')!.playableBy(
          ProtocolInfo.parse('http-get:*:audio/flac:*')!), isTrue);
    });

    test('L16 must agree on rate and channels', () {
      final sink = ProtocolInfo.parse('http-get:*:audio/L16;rate=44100;channels=2:*')!;
      expect(ProtocolInfo.parse('http-get:*:audio/L16;rate=44100;channels=2:*')!.playableBy(sink), isTrue);
      expect(ProtocolInfo.parse('http-get:*:audio/L16;rate=96000;channels=2:*')!.playableBy(sink), isFalse);
    });

    test('CXNv2 accepts FLAC; Apple local player has no Ogg', () {
      final flac = res('http-get:*:audio/x-flac:DLNA.ORG_OP=01');
      final ogg = res('http-get:*:audio/ogg:*');
      expect(ResourceSelector.select(item([flac]), cxnSinks), same(flac));
      expect(ResourceSelector.select(item([ogg]), LocalSinks.apple), isNull);
      expect(ResourceSelector.select(item([ogg]), LocalSinks.android), same(ogg));
    });

    test('best prefers hi-res lossless; data saver prefers the transcode', () {
      final hires = res('http-get:*:audio/flac:*', rate: 96000, bits: 24);
      final cd = res('http-get:*:audio/flac:*', rate: 44100, bits: 16);
      final mp3 = res('http-get:*:audio/mpeg:*', bitrate: 40000);
      final i = item([cd, mp3, hires]);
      expect(ResourceSelector.select(i, LocalSinks.android), same(hires));
      expect(ResourceSelector.select(i, LocalSinks.android,
          preference: QualityPreference.dataSaver), same(mp3));
    });

    test('rtsp and unknown protocols are skipped', () {
      final rtsp = res('rtsp-rtp-udp:*:audio/mpeg:*');
      expect(ResourceSelector.select(item([rtsp]), cxnSinks), isNull);
    });
  });

  test('UPnP time parsing and formatting', () {
    expect(parseUpnpDuration('0:04:23.974'), const Duration(minutes: 4, seconds: 23, milliseconds: 974));
    expect(parseUpnpDuration('01:00:00'), const Duration(hours: 1));
    expect(parseUpnpDuration('NOT_IMPLEMENTED'), isNull);
    expect(parseUpnpDuration(''), isNull);
    expect(formatUpnpDuration(const Duration(hours: 1, minutes: 2, seconds: 3)), '1:02:03');
  });
}

void _videoSinkTests() {
  group('which players will take video', () {
    test('a hi-fi streamer that lists only audio is not offered', () {
      // The CXNv2's own list: 40 entries, none of them video.
      final sinks = ProtocolInfo.parseList(
          'http-get:*:audio/mpeg:*,http-get:*:audio/flac:*,http-get:*:audio/L16;rate=44100;channels=2:*');
      expect(acceptsVideo(sinks), isFalse);
    });

    test('a player that lists matroska is offered', () {
      final sinks = ProtocolInfo.parseList(
          'http-get:*:audio/mpeg:*,http-get:*:video/x-matroska:*,http-get:*:video/mp4:*');
      expect(acceptsVideo(sinks), isTrue);
    });

    test('a player claiming everything is taken at its word', () {
      expect(acceptsVideo(ProtocolInfo.parseList('http-get:*:*:*')), isTrue);
    });

    test('nothing advertised is not an invitation', () {
      expect(acceptsVideo(const []), isFalse);
    });
  });
}
