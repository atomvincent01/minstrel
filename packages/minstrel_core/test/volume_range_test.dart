import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:test/test.dart';

String _scpd(String volume) => '<?xml version="1.0"?>'
    '<scpd xmlns="urn:schemas-upnp-org:service-1-0"><serviceStateTable>'
    '<stateVariable sendEvents="no"><name>Mute</name><dataType>boolean</dataType></stateVariable>'
    '$volume'
    '</serviceStateTable></scpd>';

// As a Cambridge CXNv2 declares it.
final _cxn = _scpd('<stateVariable sendEvents="no"><name>Volume</name><dataType>ui2</dataType>'
    '<allowedValueRange><minimum>0</minimum><step>1</step><maximum>30</maximum></allowedValueRange>'
    '</stateVariable>');

const _rc = 'urn:schemas-upnp-org:service:RenderingControl:1';

MediaRenderer _renderer(String service, http.Client client,
    {String host = 'r', String? manufacturer, String? model}) {
  UpnpService svc(String type, String path) => UpnpService(
        serviceType: type,
        serviceId: type,
        controlUrl: Uri.parse('http://$host/$path/control'),
        eventSubUrl: Uri.parse('http://$host/$path/event'),
        scpdUrl: Uri.parse('http://$host/$path/scpd.xml'),
      );
  final device = UpnpDevice(
    udn: 'uuid:r',
    friendlyName: 'R',
    manufacturer: manufacturer,
    modelName: model,
    deviceType: 'urn:schemas-upnp-org:device:MediaRenderer:1',
    location: Uri.parse('http://$host/description.xml'),
    icons: const [],
    services: [svc('urn:schemas-upnp-org:service:AVTransport:1', 'avt'), svc(service, 'vol')],
  );
  return MediaRenderer.fromDevices([device], SoapClient(client), client)!;
}

void main() {
  group('RenderingControl.volumeRangeIn', () {
    test('reads the declared range', () {
      expect(RenderingControl.volumeRangeIn(_cxn), (min: 0, max: 30));
    });

    test('a single point is kept, meaning a fixed volume', () {
      final fixed = _scpd('<stateVariable><name>Volume</name><dataType>ui2</dataType>'
          '<allowedValueRange><minimum>0</minimum><maximum>0</maximum></allowedValueRange></stateVariable>');
      expect(RenderingControl.volumeRangeIn(fixed), (min: 0, max: 0));
    });

    test('no range, no Volume variable or bad XML give null', () {
      expect(RenderingControl.volumeRangeIn(_scpd('<stateVariable><name>Volume</name></stateVariable>')), isNull);
      expect(RenderingControl.volumeRangeIn(_scpd('')), isNull);
      expect(RenderingControl.volumeRangeIn('not xml'), isNull);
    });
  });

  group('MediaRenderer.volumeRange', () {
    test('RenderingControl: from the service description, read once', () async {
      var reads = 0;
      final client = MockClient((req) async {
        if (req.url.path == '/vol/scpd.xml') {
          reads++;
          return http.Response(_cxn, 200);
        }
        return http.Response('', 404);
      });
      final r = _renderer(_rc, client);
      expect(await r.volumeRange(), (min: 0, max: 30));
      expect(await r.volumeRange(), (min: 0, max: 30));
      expect(reads, 1);
    });

    for (final disconnectedAgain in [false, true]) {
      test('a dropped SCPD read uses one fresh connection (second drop: $disconnectedAgain)', () async {
        final reads = <String>[];
        final r = _renderer(_rc, MockClient((req) async {
          reads.add('shared ${req.method} ${req.url.path}');
          throw http.ClientException('Disconnected');
        }));
        final range = await http.runWithClient(r.volumeRange, () => MockClient((req) async {
          reads.add('fresh ${req.method} ${req.url.path}');
          if (disconnectedAgain) throw http.ClientException('Disconnected again');
          return http.Response(_cxn, 200);
        }));
        expect(range, disconnectedAgain ? isNull : (min: 0, max: 30));
        if (!disconnectedAgain) expect(await r.volumeRange(), range);
        expect(reads, ['shared GET /vol/scpd.xml', 'fresh GET /vol/scpd.xml']);
      });
    }

    test('RenderingControl: null when the description says nothing, and a failure is retried', () async {
      var fail = true;
      var reads = 0;
      final client = MockClient((req) async {
        reads++;
        if (fail) throw Exception('offline');
        return http.Response(_scpd(''), 200);
      });
      final r = _renderer(_rc, client);
      expect(await r.volumeRange(), isNull);
      fail = false;
      expect(await r.volumeRange(), isNull);
      expect(await r.volumeRange(), isNull);
      expect(reads, 2);
    });

    test('OpenHome: the top from Characteristics', () async {
      final client = MockClient((req) async {
        expect(req.headers['SOAPACTION'] ?? req.headers['soapaction'], contains('#Characteristics'));
        return http.Response(
            '<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
            '<u:CharacteristicsResponse xmlns:u="urn:av-openhome-org:service:Volume:1">'
            '<VolumeMax>80</VolumeMax><VolumeUnity>60</VolumeUnity><VolumeSteps>80</VolumeSteps>'
            '<VolumeMilliDbPerStep>1024</VolumeMilliDbPerStep><BalanceMax>0</BalanceMax><FadeMax>0</FadeMax>'
            '</u:CharacteristicsResponse></s:Body></s:Envelope>',
            200);
      });
      final r = _renderer('urn:av-openhome-org:service:Volume:1', client);
      expect(r.volumeUnity, isNull);
      expect(await r.volumeRange(), (min: 0, max: 80));
      expect(r.volumeUnity, 60);
    });
  });

  group('WiiM fixed volume', () {
    const host = '192.168.10.8';
    const model = 'WiiM Mini Receiver';

    test('only a WiiM brand or model at a LAN address qualifies', () async {
      final client = MockClient((_) async => fail('Unexpected SOAP request'));
      await HttpOverrides.runZoned(() async {
        for (final renderer in [
          _renderer(_rc, client, host: host, manufacturer: 'Linkplay Technology Inc.', model: 'Other Receiver'),
          _renderer(_rc, client, host: host, model: 'WiiMusic'),
          _renderer(_rc, client, host: '203.0.113.1', model: model),
          _renderer(_rc, client, host: 'wiim.example.org', manufacturer: 'WiiM'),
          _renderer(_rc, client, host: '127.0.0.1', model: model),
        ]) {
          expect(await renderer.wiimFixedVolume, isFalse);
        }
      }, createHttpClient: (_) => fail('Unexpected HTTPS request'));
    });

    for (final body in ['{"volume_control":"1"}', '{"volume_control":"0"}', '{}', 'malformed', 'redirect', 'unavailable']) {
      test('one private status read, no fixed-volume writes ($body)', () async {
        final fixed = body == '{"volume_control":"1"}';
        final requests = <String>[];
        final certificate = File('test/fixtures/launchpad-cert.pem');
        final pem = certificate.readAsStringSync().replaceAll('\r', '').trim();
        final context = SecurityContext()
          ..useCertificateChain(certificate.path)
          ..usePrivateKey('test/fixtures/launchpad-key.pem');
        final server = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, context);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          requests.add('${request.method} ${request.uri}');
          if (body == 'unavailable') {
            request.response.statusCode = HttpStatus.serviceUnavailable;
            request.response.write('{"volume_control":"1"}');
          } else if (body == 'redirect') {
            request.response.statusCode = HttpStatus.found;
            request.response.headers.set(HttpHeaders.locationHeader, '/other');
          } else {
            request.response.write(body);
          }
          await request.response.close();
        });
        final tls = HttpClient()
          ..connectionFactory = (uri, proxy, port) {
            expect(uri.origin, 'https://$host');
            expect(proxy, isNull);
            // A custom connection factory must provide the TLS socket itself.
            return SecureSocket.startConnect(InternetAddress.loopbackIPv4, server.port,
                onBadCertificate: (cert) => cert.pem.trim() == pem);
          };
        final actions = <String>[];
        final soap = MockClient((request) async {
          final action = request.headers['soapaction']!.split('#').last.replaceAll('"', '');
          actions.add(action);
          return http.Response('<Envelope><Body><${action}Response><CurrentVolume>100</CurrentVolume>'
              '</${action}Response></Body></Envelope>', 200);
        });
        final renderer = _renderer(_rc, soap, host: host,
            manufacturer: fixed ? 'Linkplay Technology Inc.' : 'WiiM', model: fixed ? model : null);
        await HttpOverrides.runZoned(() async {
          final hint = renderer.wiimFixedVolume;
          await renderer.setVolume(45);
          expect(await hint, fixed);
          expect(await renderer.volume(), fixed ? isNull : 100);
        }, createHttpClient: (_) => tls);
        expect(requests, ['GET /httpapi.asp?command=getStatusEx']);
        expect(actions, fixed ? isEmpty : ['SetVolume', 'GetVolume']);
      });
    }
  });
}
