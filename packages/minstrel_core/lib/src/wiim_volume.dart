import 'dart:convert';
import 'dart:io';

import 'device.dart';
import 'home_proxy.dart';

/// WiiM still advertises 0–100 over UPnP when Fixed Volume Output is on.
/// An unavailable hint leaves the renderer's normal volume path in place.
Future<bool> readWiimFixedVolume(UpnpDevice device) async {
  final status = await withWiimApi(device, (send) => send('getStatusEx'));
  return status?['volume_control'] == '1';
}

typedef WiimCommand = Future<Map<String, dynamic>?> Function(String command, {bool Function()? allowed});

/// Reuse one direct HTTPS connection for the commands in this operation.
Future<T?> withWiimApi<T>(UpnpDevice device, Future<T?> Function(WiimCommand send) operation) async {
  if (!device.isWiiM) return null;
  final uri = Uri(scheme: 'https', host: device.location.host, path: '/httpapi.asp');
  if (!await isLocalAddress(uri.authority)) return null;

  // Never reuse this exception for discovery, SOAP, redirects or a proxy.
  final client = HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..badCertificateCallback = (cert, host, port) =>
        host == uri.host && port == uri.port && cert.issuer == cert.subject;

  Future<Map<String, dynamic>?> send(String command, {bool Function()? allowed}) async {
    final request = await client.getUrl(uri.replace(query: 'command=${Uri.encodeComponent(command)}'));
    request.followRedirects = false;
    if (allowed != null && !allowed()) {
      request.abort();
      await request.done;
      return null;
    }
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) return null;
    final bytes = <int>[];
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 64 * 1024) return null;
      bytes.addAll(chunk);
    }
    try {
      final body = utf8.decode(bytes).trim();
      if (body == 'OK') return {'status': 'OK'};
      final data = jsonDecode(body);
      return data is Map<String, dynamic> ? data : null;
    } on FormatException {
      return null;
    }
  }

  try {
    return await operation(send).timeout(const Duration(seconds: 2));
  } on Exception {
    return null;
  } finally {
    client.close(force: true);
  }
}
