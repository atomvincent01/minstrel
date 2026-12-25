import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

const wiimHost = '192.168.10.8';

/// Route each direct WiiM HTTPS session to the same loopback fixture.
Future<void> withWiimServer(void Function(HttpRequest) respond, Future<void> Function() run) async {
  final certificate = File('test/fixtures/launchpad-cert.pem');
  final pem = certificate.readAsStringSync().replaceAll('\r', '').trim();
  final context = SecurityContext()
    ..useCertificateChain(certificate.path)
    ..usePrivateKey('test/fixtures/launchpad-key.pem');
  final server = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, context);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    expect(request.method, 'GET');
    expect(request.uri.path, '/httpapi.asp');
    respond(request);
    await request.response.close();
  });
  final outer = Zone.current;
  await HttpOverrides.runZoned(run, createHttpClient: (_) {
    // Construct the real client outside the override for each operation.
    return outer.run(() => HttpClient())
      ..connectionFactory = (uri, proxy, port) {
        expect(uri.origin, 'https://$wiimHost');
        expect(proxy, isNull);
        // A custom connection factory must provide the TLS socket itself.
        return SecureSocket.startConnect(InternetAddress.loopbackIPv4, server.port,
            onBadCertificate: (cert) => cert.pem.trim() == pem);
      };
  });
}
