import 'dart:convert';

import 'device.dart';
import 'wiim_volume.dart';

enum WiiMEqKind { graphic, parametric, off }

typedef WiiMEq = ({WiiMEqKind kind, String name});
typedef WiiMReading = ({bool wifi, int? volume, WiiMEq? eq});

const _plugins = {
  WiiMEqKind.graphic: 'http://moddevices.com/plugins/caps/Eq10HP',
  WiiMEqKind.parametric: 'http://moddevices.com/plugins/caps/EqNp',
};
const _off = (kind: WiiMEqKind.off, name: '');
const WiiMReading _away = (wifi: false, volume: null, eq: null);

/// WiiM's named EQ profiles are separate for each input and plugin.
class WiiMSound {
  final UpnpDevice _device;
  WiiMEq? _verified;

  WiiMSound(this._device);

  /// Missing or conflicting source information is not an input change.
  /// A null EQ includes live edits the device hasn't saved as a preset.
  Future<WiiMReading?> read() => withWiimApi(_device, (send) async {
    final reading = await _state(send);
    final eq = reading?.eq;
    // Avoid reloading the same list on every poll. Recheck before each write.
    if (eq != null && eq != _off && eq != _verified &&
        !(await _presets(send, eq.kind)).contains(eq)) {
      _verified = null;
      return (wifi: true, volume: reading!.volume, eq: null);
    }
    _verified = eq;
    return reading;
  });

  Future<List<WiiMEq>> presets() async {
    _verified = null;
    return await withWiimApi(_device, (send) async {
      final options = <WiiMEq>[];
      for (final kind in _plugins.keys) {
        options.addAll(await _presets(send, kind));
      }
      if (options.isNotEmpty) options.add(_off);
      return options;
    }) ?? [];
  }

  Future<List<WiiMEq>> _presets(WiimCommand send, WiiMEqKind kind) async {
    final data = await send('EQv2GetList:${_plugins[kind]}');
    final custom = data?['custom'];
    final preset = data?['preset'];
    if (data == null || data['error'] != null || (data['status'] ?? 'OK') != 'OK' ||
        custom is! List || preset is! List) {
      return [];
    }
    final names = {...custom, ...preset};
    if (names.any((name) => name is! String)) return [];
    return [for (final name in names.cast<String>()) if (name.trim().isNotEmpty) (kind: kind, name: name)];
  }

  String? _source(Map<String, dynamic>? band) {
    final name = band?['source_name'];
    if (name is! String || band?['status'] != 'OK' || band?['error'] != null) return null;
    return name.trim().toLowerCase().replaceAll(RegExp('[-_ ]'), '');
  }

  Future<WiiMReading?> _state(WiimCommand send) async {
    final band = await send('EQGetBand');
    final source = _source(band);
    const external = {
      'hdmi', 'hdmiarc', 'arc', 'optical', 'opticalin', 'spdif', 'coax', 'coaxial',
      'linein', 'linein2', 'aux', 'auxin', 'rca', 'phono', 'phonoin', 'bluetooth', 'bt', 'usb', 'usbdac',
    };
    if (external.contains(source)) return _away;

    final player = await send('getPlayerStatus');
    if (player == null || player['error'] != null || player['status'] == 'Failed') return null;
    final mode = player['mode']?.toString();
    // Only physical input modes can establish a switch without EQ data.
    // Other streaming services and idle/unknown modes stay inconclusive.
    const inputs = {'4', '5', '6', '11', '16', '40', '41', '42', '43', '44', '45', '47', '49', '51', '54', '58'};
    if (source != 'wifi') return inputs.contains(mode) ? _away : null;
    if (mode != '10') return null;
    final volume = int.tryParse(player['vol']?.toString() ?? '', radix: 10);
    return (
      wifi: true,
      volume: volume != null && volume >= 0 && volume <= 100 ? volume : null,
      eq: await _active(send, band),
    );
  }

  Future<WiiMEq?> _active(WiimCommand send, Map<String, dynamic>? band) async {
    // An inactive graphic plugin may hide an active parametric one. Each
    // response must still describe the music input, never RoomFit (level 2).
    for (final entry in _plugins.entries) {
      if (entry.key == WiiMEqKind.parametric) band = await send('EQGetLV2Band:${entry.value}');
      if (band == null || _source(band) != 'wifi' ||
          band['pluginURI'] != entry.value || (band['EQLevel'] ?? 1).toString() != '1') {
        return null;
      }
      if (band['EQStat'] == 'On') {
        final name = band['Name'];
        return name is String && name.trim().isNotEmpty ? (kind: entry.key, name: name) : null;
      }
      if (band['EQStat'] != 'Off') return null;
    }
    return _off;
  }

  /// Target only Wi-Fi, even if the input changes while the request is in
  /// flight. A successful response alone does not confirm the requested EQ.
  Future<bool> select(WiiMEq eq, {required bool Function() allowed}) async {
    if (!allowed() || (eq.kind == WiiMEqKind.off && eq != _off)) return false;
    return await withWiimApi(_device, (send) async {
      if (eq != _off && !(await _presets(send, eq.kind)).contains(eq)) return false;
      final current = (await _state(send))?.eq;
      if (current == null || !allowed()) return false;
      if (current == eq) return true;
      final command = eq == _off ? 'EQSourceOff' : 'EQv2SourceLoad';
      final payload = jsonEncode({
        'source_name': 'wifi',
        'pluginURI': _plugins[eq == _off ? current.kind : eq.kind],
        if (eq != _off) 'Name': eq.name,
      });
      final ack = await send('$command:$payload', allowed: allowed);
      if (ack == null || ack['status'] != 'OK' || ack['error'] != null) return false;
      return (await _state(send))?.eq == eq && allowed();
    }) ?? false;
  }
}
