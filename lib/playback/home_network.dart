import 'dart:io';

import 'package:flutter/services.dart';
import 'package:minstrel_core/minstrel_core.dart';

/// A home is a directly connected library on the LAN where a renderer
/// was chosen. Neither a private address nor a reachable proxy is enough.
class HomeNetwork {
  final DeviceRegistry registry;

  HomeNetwork(this.registry);

  static const _channel = MethodChannel('org.minstrelplayer/lan');

  /// Returns the network and server identities to remember on first use,
  /// or the existing identity when the same home is found again.
  Future<List<String>?> identify(List<String> saved, String? rendererId, {required bool verify}) async {
    final servers = registry.lanServers.where((s) => s.udn.isNotEmpty).toList();
    if (servers.isEmpty) return null;
    final learning = saved.length < 2;
    final renderer = learning && rendererId != null ? registry.renderer(rendererId) : null;
    if (learning && renderer == null) return null;
    try {
      final prefixes = await _channel.invokeMapMethod<String, int>('prefixes');
      if (prefixes == null || prefixes.isEmpty) return null;
      final network = learning ? _network(renderer!.device.location, prefixes) : saved.first;
      if (network == null) return null;
      final matches = servers.where((s) =>
          (learning || saved.skip(1).contains(s.udn)) && _network(s.device.location, prefixes) == network);
      if (learning) {
        // A second library on this LAN can still identify it while the
        // first one is offline. Only learn freshly confirmed servers.
        final ids = await Future.wait(matches.map((s) async => await registry.confirmServer(s) ? s.udn : null));
        final available = ids.whereType<String>();
        return available.isEmpty ? null : [network, ...available];
      }
      for (final server in matches) {
        if (!verify || await registry.confirmServer(server)) return saved;
      }
    } on PlatformException {
      // The active interface can disappear between reading its address and mask.
    } on MissingPluginException {
      // Keep playing locally when the platform cannot identify the LAN.
    }
    return null;
  }

  static String? _network(Uri location, Map<String, int> prefixes) {
    int? ipv4(String address) {
      final ip = InternetAddress.tryParse(address);
      if (ip == null || ip.type != InternetAddressType.IPv4 || ip.isLoopback) return null;
      return ip.rawAddress.fold<int>(0, (v, byte) => (v << 8) | byte);
    }

    final peer = ipv4(location.host);
    if (peer == null) return null;
    for (final entry in prefixes.entries) {
      final local = ipv4(entry.key);
      final bits = entry.value;
      if (local == null || bits <= 0 || bits > 32) continue;
      final mask = 0xffffffff << (32 - bits);
      if ((peer & mask) == (local & mask)) return '${peer & mask}/$bits';
    }
    return null;
  }
}
