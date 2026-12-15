import 'dart:convert';
import 'dart:io';

import 'device.dart';
import 'home_proxy.dart';

/// WiiM still advertises 0–100 over UPnP when Fixed Volume Output is on.
/// An unavailable hint leaves the renderer's normal volume path in place.
Future<bool> readWiimFixedVolume(UpnpDevice device) async {
  if (!device.isWiiM) return false;
  final uri = Uri(scheme: 'https', host: device.location.host, path: '/httpapi.asp',
      queryParameters: {'command': 'getStatusEx'});
  if (!await isLocalAddress(uri.authority)) return false;

  // Never reuse this exception for discovery, SOAP, redirects or a proxy.
  final client = HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..badCertificateCallback = (cert, host, port) =>
        host == uri.host && port == uri.port && cert.issuer == cert.subject;

  Future<bool> read() async {
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) return false;
    final bytes = <int>[];
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 64 * 1024) return false;
      bytes.addAll(chunk);
    }
    final status = jsonDecode(utf8.decode(bytes));
    return status is Map && status['volume_control'] == '1';
  }

  try {
    return await read().timeout(const Duration(seconds: 2));
  } on Exception {
    return false;
  } finally {
    client.close(force: true);
  }
}
