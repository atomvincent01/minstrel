import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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
      expect(d.service('ContentDirectory')!.deviceUdn, d.udn);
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

  test('destination browsing limits Gerbera to its visible physical tree and follows short pages safely', () async {
    final service = UpnpDevice.parseAll(fixture('minimserver-device.xml'), Uri.parse('http://server/'))
        .single.service('ContentDirectory')!;
    final device = UpnpDevice.parseAll('<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
        '<UDN>uuid:gerbera</UDN><modelName>Gerbera</modelName><manufacturer>Gerbera Contributors</manufacturer>'
        '</device></root>', Uri.parse('http://server/')).single;
    String folder(String id, String parent, {bool writable = false}) =>
        '<container id="$id" parentID="$parent" restricted="${writable ? 0 : 1}"><dc:title>Folder $id</dc:title>'
        '<upnp:class>object.container</upnp:class>${writable ? "<upnp:createClass>${DidlContainer.playlistClass}</upnp:createClass>" : ""}</container>';
    final roots = [folder('virtual', '0'), folder('1', '0')];
    final contents = {
      '0': roots,
      'virtual': [folder('other', 'virtual', writable: true)],
      '1': [folder('parent', '1')],
      'parent': [folder('1', 'parent'), folder('4', 'parent', writable: true), folder('5', 'parent', writable: true)],
    };
    final browsed = <String>[];
    var refuseRootMetadata = false;
    var actions = ['CreateObject', 'CreateReference'];
    final soap = SoapClient(MockClient((request) async {
      if (request.method == 'GET') {
        final list = actions.map((name) => '<action><name>$name</name></action>').join();
        return http.Response('<scpd><actionList>$list</actionList></scpd>', 200);
      }
      final call = XmlDocument.parse(request.body).rootElement.descendantElements.singleWhere((e) => e.name.local == 'Browse');
      final args = {for (final e in call.childElements) e.name.local: e.innerText};
      final id = args['ObjectID']!;
      browsed.add(id);
      if (id == 'vanished' || (refuseRootMetadata && id == '0' && args['BrowseFlag'] == 'BrowseMetadata')) {
        return http.Response('<Envelope><Body/></Envelope>', 503);
      }
      final entries = args['BrowseFlag'] == 'BrowseMetadata' ? [folder(id, '-1')] : contents[id]!;
      final page = entries.skip(int.parse(args['StartingIndex']!)).take(1);
      final response = '<BrowseResponse><Result>${XmlText(wrapDidlLite(page.join())).toXmlString()}</Result>'
          '<NumberReturned>${page.length}</NumberReturned><TotalMatches>${entries.length}</TotalMatches></BrowseResponse>';
      return http.Response('<Envelope><Body>$response</Body></Envelope>', 200);
    }));
    final directory = ContentDirectory(soap, service);

    final destinations = await directory.playlistDestinations(device: device).toList();
    expect(destinations.map((d) => d.folder.id), ['4', '5']);
    expect(destinations.first.ancestors.map((d) => d.id), ['1', 'parent']);
    expect(browsed, ['0', '0', '0', '1', 'parent', 'parent', 'parent']);

    browsed.clear();
    expect(await directory.playlistDestinations(device: device, forMove: true).toList(), isEmpty);
    actions = ['X_gerbera.io_MovePlaylist'];
    final moves = ContentDirectory(soap, service);
    expect(await moves.playlistDestinations(forMove: true).toList(), isEmpty);
    expect(browsed, isEmpty);
    final targets = await moves.playlistDestinations(device: device, forMove: true).toList();
    expect(targets.map((d) => d.folder.id), ['4', '5']);
    expect(browsed, ['0', '0', '1', 'parent', 'parent', 'parent']);

    String playlist(String id, String parent, {bool restricted = false}) =>
        '<container id="$id" parentID="$parent" restricted="${restricted ? 1 : 0}"><dc:title>Mix</dc:title>'
        '<upnp:class>${DidlContainer.playlistClass}</upnp:class></container>';
    final source = parseDidlLite(wrapDidlLite(playlist('source', '5'))).single as DidlContainer;
    Future<DidlContainer?> conflict(List<String> playlists) {
      contents['4'] = [
        '<item id="file" parentID="4" restricted="1"><dc:title>Mix</dc:title>'
            '<upnp:class>object.item.playlistItem</upnp:class></item>',
        ...playlists,
      ];
      return moves.playlistMoveConflict(source, targets.first.folder);
    }
    final existing = playlist('old', '4');
    expect(await conflict([]), isNull);
    expect((await conflict([existing]))?.id, 'old');
    await expectLater(conflict([existing, playlist('second', '4')]), throwsStateError);
    await expectLater(conflict([playlist('old', '4', restricted: true)]), throwsStateError);
    await expectLater(conflict([playlist('source', '4')]), throwsStateError);
    await expectLater(conflict([playlist('old', 'other')]), throwsFormatException);
    await expectLater(moves.playlistMoveConflict(source, targets.last.folder), throwsStateError);
    await expectLater(moves.playlistMoveConflict(source, targets.first.ancestors.last), throwsStateError);

    roots.removeLast(); // This client cannot see Gerbera's standard filesystem root.
    browsed.clear();
    expect(await moves.playlistDestinations(device: device, forMove: true).toList(), isEmpty);
    expect(browsed, ['0']);
    browsed.clear();
    expect(await directory.playlistDestinations(device: device).map((d) => d.folder.id).toList(), ['other']);
    expect(browsed, ['0', '0', 'virtual']);

    final firstPage = BrowseResult(parseDidlLite(wrapDidlLite(folder('vanished', 'selection') + folder('virtual', 'selection'))), 2, 0);
    final failures = <Object>[];
    browsed.clear();
    final partial = await directory.playlistDestinations(below: 'selection', firstPage: firstPage)
        .handleError((Object error) => failures.add(error)).toList();
    expect(partial.map((d) => d.folder.id), ['other']);
    expect(failures.single, isA<UpnpActionException>());
    expect(browsed, ['vanished', 'virtual']);

    refuseRootMetadata = true;
    failures.clear();
    browsed.clear();
    final children = await directory.playlistDestinations(device: device)
        .handleError((Object error) => failures.add(error)).toList();
    expect(children.map((d) => d.folder.id), ['other']);
    expect(failures.single, isA<UpnpActionException>());
    expect(browsed, ['0', '0', 'virtual']);
  });

  test('server playlists use advertised actions and returned object IDs', () async {
    final service = UpnpDevice.parseAll(fixture('minimserver-device.xml'), Uri.parse('http://server/'))
        .single.service('ContentDirectory')!;
    final requests = <String>[];
    var descriptions = 0;
    var replacement = '';
    final cd = ContentDirectory(SoapClient(MockClient((req) async {
      if (req.method == 'GET') {
        expect(req.url, service.scpdUrl);
        if (++descriptions == 1) return http.Response('temporarily unavailable', 503);
        return http.Response('<scpd><actionList><action><name>CreateObject</name></action>'
            '<action><name>CreateReference</name></action><action><name>UpdateObject</name></action>'
            '<action><name>X_gerbera.io_MovePlaylist</name></action></actionList>'
            '<serviceStateTable><stateVariable><name>DestroyObject</name></stateVariable></serviceStateTable>'
            '</scpd>', 200);
      }
      expect(req.url, service.controlUrl);
      final call = XmlDocument.parse(req.body).rootElement.childElements.single.childElements.single;
      final action = call.name.local;
      requests.add(action);
      final args = {for (final e in call.childElements) e.name.local: e.innerText};
      String output;
      if (action == 'CreateObject') {
        final container = parseDidlLite(args['Elements']!).single as DidlContainer;
        expect(container.id, isEmpty);
        expect(container.parentId, args['ContainerID']);
        if (container.parentId == 'root&1') {
          expect(container.title, 'Rock & <Soul>');
          expect(container.upnpClass, 'object.container.storageFolder');
          output = '<ObjectID>folder&amp;1</ObjectID>';
        } else {
          expect(container.parentId, 'folder&1');
          expect(container.title, 'März <Live> & Mix');
          expect(container.isWritablePlaylist, isTrue);
          output = '<ObjectID>play-1</ObjectID>';
        }
      } else if (action == 'CreateReference') {
        expect(args, {'ContainerID': 'play-1', 'ObjectID': 'track&42'});
        output = '<NewID>ref-1</NewID>';
      } else if (action == 'X_gerbera.io_MovePlaylist') {
        expect(args, {'ObjectID': 'play-1', 'DestinationID': 'folder&2', 'ReplaceID': replacement});
        output = '<NewID>physical-1</NewID>';
      } else if (action == ContentDirectory.renamePlaylistAction) {
        expect(args, {
          'ObjectID': 'play-1',
          'CurrentTagValue': '<dc:title>März &lt;Live&gt; &amp; Mix</dc:title>',
          'NewTagValue': r'<dc:title>Déjà\, vu \\ &amp; &lt;Jazz&gt;</dc:title>',
        });
        output = '';
      } else {
        expect(args, switch (action) {
          ContentDirectory.reorderPlaylistAction => {'ContainerID': 'play-1', 'ExpectedOrder': '3,5,4', 'NewOrder': '5,4,3'},
          ContentDirectory.updatePlaylistAction => {'ContainerID': 'play-1', 'ExpectedOrder': '5,4,3', 'NewOrder': ''},
          _ => {'ObjectID': 'play-1'},
        });
        output = '';
      }
      return http.Response('<Envelope><Body><${action}Response>$output</${action}Response></Body></Envelope>', 200);
    })), service);
    await expectLater(cd.playlistActions(), throwsA(isA<http.ClientException>()));
    final pending = cd.playlistActions();
    expect(cd.playlistActions(), same(pending));
    expect(await pending, {'CreateObject', 'CreateReference', 'UpdateObject', 'X_gerbera.io_MovePlaylist'});
    expect(cd.playlistActions(), same(pending));
    expect(descriptions, 2);
    final folder = await cd.createFolder('root&1', 'Rock & <Soul>');
    expect(folder, 'folder&1');
    final playlist = await cd.createPlaylist(folder, 'März <Live> & Mix');
    expect(await cd.addToPlaylist(playlist, 'track&42'), 'ref-1');
    await cd.reorderPlaylist(playlist, ['3', '5', '4'], ['5', '4', '3']);
    await cd.updatePlaylist(playlist, ['5', '4', '3'], []);
    await cd.renamePlaylist(playlist, 'März <Live> & Mix', r'Déjà, vu \ & <Jazz>');
    expect(await cd.movePlaylist(playlist, 'folder&2'), 'physical-1');
    replacement = 'old&1';
    expect(await cd.movePlaylist(playlist, 'folder&2', replaceId: replacement), 'physical-1');
    await cd.deletePlaylist(playlist);
    expect(requests, ['CreateObject', 'CreateObject', 'CreateReference', 'X_gerbera.io_ReorderPlaylist', 'X_gerbera.io_UpdatePlaylist',
      'UpdateObject', 'X_gerbera.io_MovePlaylist', 'X_gerbera.io_MovePlaylist', 'DestroyObject']);
  });

  group('DIDL-Lite', () {
    test('only advertised writable containers are playlist destinations', () {
      final containers = parseDidlLite(wrapDidlLite(
        '<container id="1" restricted="0"><upnp:createClass>object.container.playlistContainer</upnp:createClass></container>'
        '<container id="2" restricted="1"><upnp:createClass>object.container.playlistContainer</upnp:createClass></container>'
        '<container id="3" restricted="false"><upnp:createClass includeDerived="1">object.container</upnp:createClass></container>'
        '<container id="4" restricted="0"><upnp:class>object.container.playlistContainer.mix</upnp:class></container>'
        '<container id="5"><upnp:class>object.container.playlistContainer</upnp:class></container>'
        '<container id="6" restricted="0"><upnp:createClass includeDerived="0">object.container</upnp:createClass></container>'
        '<container id="7" restricted="0"><upnp:createClass>object.container.storageFolder</upnp:createClass></container>'
        '<container id="8" restricted="1"><upnp:createClass>object.container.storageFolder</upnp:createClass></container>',
      )).whereType<DidlContainer>();
      expect(containers.where((c) => c.canCreatePlaylist).map((c) => c.id), ['1', '3']);
      expect(containers.where((c) => c.canCreateFolder).map((c) => c.id), ['3', '7']);
      expect(containers.where((c) => c.isWritablePlaylist).map((c) => c.id), ['4']);
    });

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

    test('only the selected HTTP FLAC can advertise time seeking', () {
      for (final op in ['10', '11']) {
        final track = parseDidlLite(wrapDidlLite(
            '<item id="1" parentID="0"><dc:title>Track</dc:title>'
            '<res protocolInfo="http-get:*:audio/mpeg:*">http://s/small</res>'
            '<res protocolInfo="http-get:*:audio/x-flac:DLNA.ORG_PN=FLAC;DLNA.ORG_OP=$op;DLNA.ORG_CI=1">'
            'http://s/original</res></item>')).single as DidlItem;
        for (final sinks in [LocalSinks.apple, LocalSinks.android]) {
          final selected = ResourceSelector.select(track, sinks)!;
          expect(selected.withUri(Uri.parse('https://home/track')).supportsTimeSeek, isTrue);
          expect(selected.withUri(Uri.parse('file:///copy.flac')).supportsTimeSeek, isFalse);
          expect(ResourceSelector.select(track, sinks, preference: QualityPreference.dataSaver)!.supportsTimeSeek,
              isFalse);
        }
      }
      for (final info in ['*', 'DLNA.ORG_OP=00', 'DLNA.ORG_OP=01', 'DLNA.ORG_OP=101', 'X-DLNA.ORG_OP=10']) {
        expect(res('http-get:*:audio/flac:$info').supportsTimeSeek, isFalse, reason: info);
      }
      expect(res('http-get:*:audio/aac:DLNA.ORG_OP=11').supportsTimeSeek, isFalse);
      expect(res('rtsp-rtp-udp:*:audio/flac:DLNA.ORG_OP=11').supportsTimeSeek, isFalse);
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

  test('DLNA time seeks retain milliseconds and read the actual start', () {
    const position = Duration(milliseconds: 12345);
    expect(formatTimeSeekRange(Duration.zero), 'npt=0.000-');
    expect(formatTimeSeekRange(position), 'npt=12.345-');
    expect(() => formatTimeSeekRange(-position), throwsArgumentError);
    expect(parseTimeSeekStart('npt=0:00:12.345-0:01:30.000/0:01:30.000'), position);
    expect(parseTimeSeekStart('npt=12.345-90/* bytes=100-199/200'), position);
    expect(parseTimeSeekStart('npt=0-*/*'), Duration.zero);
  });

  test('a missing, malformed or impossible time range cannot confirm a seek', () {
    for (final header in [
      null, 'npt=12.345-', 'npt=-1-90/90', 'npt=0:60:00-90/90', 'npt=0:00:60-90/90',
      'npt=NaN-90/90', 'npt=12345678901234567890-*/*', 'npt=20-10/90', 'npt=20-91/90',
      'npt=90-*/90', 'npt=12-90/90junk',
    ]) {
      expect(parseTimeSeekStart(header), isNull, reason: header);
    }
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
