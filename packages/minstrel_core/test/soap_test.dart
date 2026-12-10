import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:test/test.dart';

class _TrackedClient extends MockClient {
  _TrackedClient(super.fn);

  bool closed = false;

  @override
  void close() {
    closed = true;
    super.close();
  }
}

void main() {
  final url = Uri.parse('http://renderer/PlayQueue.xml');

  for (final disconnectedAgain in [false, true]) {
    test('SCPD retries a dropped connection once and closes the new client '
        '(second disconnect: $disconnectedAgain)', () async {
      final requests = <String>[];
      final shared = _TrackedClient((request) async {
        requests.add('shared ${request.method} ${request.url}');
        throw http.ClientException('Connection closed before full header', url);
      });
      final fresh = _TrackedClient((request) async {
        requests.add('fresh ${request.method} ${request.url}');
        if (disconnectedAgain) throw http.ClientException('Disconnected again', url);
        return http.Response('<scpd><actionList><action><name>BrowseQueue</name></action></actionList></scpd>', 200);
      });
      final actions = http.runWithClient(
        () => SoapClient(shared).actionNames(url, retryOnDisconnect: true),
        () => fresh,
      );
      if (disconnectedAgain) {
        await expectLater(actions, throwsA(isA<http.ClientException>()));
      } else {
        expect(await actions, {'BrowseQueue'});
      }
      expect(requests, ['shared GET $url', 'fresh GET $url']);
      expect(fresh.closed, isTrue);
      expect(shared.closed, isFalse);
    });
  }

  test('an HTTP error or a probe without opt-in never opens a new connection', () async {
    final soap = SoapClient(MockClient((request) async {
      if (request.url == url) return http.Response('Not found', 404);
      throw http.ClientException('Disconnected', request.url);
    }));
    await http.runWithClient(() async {
      await expectLater(soap.actionNames(url, retryOnDisconnect: true), throwsA(isA<http.ClientException>()));
      await expectLater(soap.actionNames(url.resolve('ContentDirectory.xml')), throwsA(isA<http.ClientException>()));
    }, () => fail('Unexpected new client'));
  });
}
