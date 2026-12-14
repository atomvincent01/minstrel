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

MediaRenderer _renderer(String service, http.Client client) {
  UpnpService svc(String type, String path) => UpnpService(
        serviceType: type,
        serviceId: type,
        controlUrl: Uri.parse('http://r/$path/control'),
        eventSubUrl: Uri.parse('http://r/$path/event'),
        scpdUrl: Uri.parse('http://r/$path/scpd.xml'),
      );
  final device = UpnpDevice(
    udn: 'uuid:r',
    friendlyName: 'R',
    manufacturer: null,
    modelName: null,
    deviceType: 'urn:schemas-upnp-org:device:MediaRenderer:1',
    location: Uri.parse('http://r/description.xml'),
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
      final r = _renderer('urn:schemas-upnp-org:service:RenderingControl:1', client);
      expect(await r.volumeRange(), (min: 0, max: 30));
      expect(await r.volumeRange(), (min: 0, max: 30));
      expect(reads, 1);
    });

    test('RenderingControl: null when the description says nothing, and a failure is retried', () async {
      var fail = true;
      var reads = 0;
      final client = MockClient((req) async {
        reads++;
        if (fail) throw Exception('offline');
        return http.Response(_scpd(''), 200);
      });
      final r = _renderer('urn:schemas-upnp-org:service:RenderingControl:1', client);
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
}
