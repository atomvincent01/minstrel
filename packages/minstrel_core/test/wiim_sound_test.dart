import 'dart:convert';
import 'dart:io';

import 'package:minstrel_core/minstrel_core.dart';
import 'package:test/test.dart';

import 'wiim_server.dart';

const _graphic = 'http://moddevices.com/plugins/caps/Eq10HP';
const _parametric = 'http://moddevices.com/plugins/caps/EqNp';
const _flat = (kind: WiiMEqKind.graphic, name: 'Flat');
const _peq = (kind: WiiMEqKind.parametric, name: 'Bass & strings');
const _off = (kind: WiiMEqKind.off, name: '');

WiiMSound _sound({String host = wiimHost, String model = 'WiiM Ultra'}) => WiiMSound(UpnpDevice(
  udn: 'uuid:r',
  friendlyName: 'WiiM',
  manufacturer: 'Linkplay Technology Inc.',
  modelName: model,
  deviceType: 'urn:schemas-upnp-org:device:MediaRenderer:1',
  location: Uri.parse('http://$host:49152/description.xml'),
  icons: const [],
  services: const [],
));

Map<String, Object> _band(String plugin, String name, {String source = 'wifi', bool on = true}) => {
  'status': 'OK', 'source_name': source, 'EQLevel': 1, 'pluginURI': plugin,
  'EQStat': on ? 'On' : 'Off', 'Name': name,
};

void main() {
  test('never opens a connection for other brands or public addresses', () async {
    await HttpOverrides.runZoned(() async {
      for (final sound in [_sound(model: 'Other'), _sound(host: '203.0.113.1')]) {
        expect(await sound.read(), isNull);
        expect(await sound.presets(), isEmpty);
        expect(await sound.select(_flat, allowed: () => true), isFalse);
      }
    }, createHttpClient: (_) => fail('Unexpected HTTPS request'));
  });

  late Map<String, Object> replies;
  late List<String> commands;
  setUp(() {
    commands = [];
    replies = {
      'EQGetBand': _band(_graphic, 'Flat'),
      'EQGetLV2Band:$_parametric': _band(_parametric, 'TV', on: false),
      'getPlayerStatus': {'mode': '10', 'vol': '30', 'eq': '0', 'status': 'play'},
      'EQv2GetList:$_graphic': {'custom': ['Flat'], 'preset': ['Flat', 'Jazz']},
      'EQv2GetList:$_parametric': {'custom': [_peq.name], 'preset': ['Flat']},
    };
  });

  Future<void> serve(Future<void> Function(WiiMSound) run, {void Function(String)? onRequest}) {
    return withWiimServer((request) {
      final command = request.uri.queryParameters['command']!;
      commands.add(command);
      onRequest?.call(command);
      final reply = replies[command] ?? fail('Unexpected command: $command');
      request.response.write(reply is String ? reply : jsonEncode(reply));
    }, () => run(_sound()));
  }

  test('only reads the active plugin list when the music preset changes', () => serve((sound) async {
    const reading = (wifi: true, volume: 30, eq: _flat);
    expect(await sound.read(), reading);
    expect(await sound.read(), reading);
    expect(commands, ['EQGetBand', 'getPlayerStatus', 'EQv2GetList:$_graphic', 'EQGetBand', 'getPlayerStatus']);
    replies['EQGetBand'] = _band(_graphic, 'Unsaved');
    expect(await sound.read(), (wifi: true, volume: 30, eq: null));
    replies['EQGetBand'] = _band(_graphic, '');
    expect(await sound.read(), (wifi: true, volume: 30, eq: null));
    expect(commands.last, 'getPlayerStatus');
    replies['EQGetBand'] = _band(_graphic, 'Flat', on: false);
    expect((await sound.read())?.eq, _off);
    replies['EQGetLV2Band:$_parametric'] = _band(_parametric, _peq.name);
    expect((await sound.read())?.eq, _peq);
    replies['EQGetLV2Band:$_parametric'] = _band(_parametric, _peq.name, source: 'hdmi');
    expect((await sound.read())?.eq, isNull);
  }));

  test('only an identified external input signals departure, never a TV volume', () => serve((sound) async {
    const away = (wifi: false, volume: null, eq: null);
    for (final source in ['HDMI ARC', 'optical', 'line-in', 'line_in', 'linein', 'aux', 'phono', 'usb']) {
      replies['EQGetBand'] = _band(_graphic, 'TV', source: source);
      expect(await sound.read(), away);
    }
    expect(commands, everyElement('EQGetBand'));
    replies['EQGetBand'] = 'malformed';
    for (final mode in [40, 41, 43, 49, 54]) {
      replies['getPlayerStatus'] = {'mode': mode, 'vol': 91};
      expect(await sound.read(), away);
    }
    for (final mode in [10, 31, 32, 60]) {
      replies['getPlayerStatus'] = {'mode': mode, 'vol': 91};
      expect(await sound.read(), isNull);
    }
    replies['EQGetBand'] = _band(_graphic, 'Flat');
    for (final mode in ['49', '31', '0', 'unknown']) {
      replies['getPlayerStatus'] = {'mode': mode, 'vol': 91};
      expect(await sound.read(), isNull);
      expect(await sound.select(_off, allowed: () => true), isFalse);
    }
    replies['getPlayerStatus'] = {'mode': 10, 'vol': 101};
    expect(await sound.read(), (wifi: true, volume: null, eq: _flat));
  }));

  test('separates same-name profiles and rejects stale or malformed choices', () => serve((sound) async {
    expect(await sound.presets(), [
      _flat, (kind: WiiMEqKind.graphic, name: 'Jazz'), _peq, (kind: WiiMEqKind.parametric, name: 'Flat'), _off,
    ]);
    replies['EQv2GetList:$_parametric'] = {'custom': [], 'preset': ['Flat']};
    expect(await sound.select(_peq, allowed: () => true), isFalse);
    replies['EQv2GetList:$_graphic'] = {'custom': [42], 'preset': ['Flat']};
    expect(await sound.select(_flat, allowed: () => true), isFalse);
    expect(await sound.select((kind: WiiMEqKind.off, name: 'Flat'), allowed: () => true), isFalse);
    expect(commands.every((c) => c.startsWith('EQv2GetList:')), isTrue);
  }));

  test('a change of owner during the source check prevents a write', () async {
    var allowed = true;
    await serve((sound) async {
      expect(await sound.select(_peq, allowed: () => allowed), isFalse);
    }, onRequest: (command) {
      if (command == 'getPlayerStatus') allowed = false;
    });
    expect(commands.last, 'getPlayerStatus');
  });

  test('a source-specific load or off must be confirmed by both plugins', () async {
    final load = 'EQv2SourceLoad:${jsonEncode({'source_name': 'wifi', 'pluginURI': _parametric, 'Name': _peq.name})}';
    final off = 'EQSourceOff:${jsonEncode({'source_name': 'wifi', 'pluginURI': _parametric})}';
    replies[load] = {'status': 'OK'};
    replies[off] = 'OK';
    var apply = false;
    await serve((sound) async {
      expect(await sound.select(_peq, allowed: () => true), isFalse);
      apply = true;
      expect(await sound.select(_peq, allowed: () => true), isTrue);
      expect(await sound.select(_off, allowed: () => true), isTrue);
    }, onRequest: (command) {
      if (!apply) return;
      if (command == load || command == off) {
        replies['EQGetBand'] = _band(_graphic, 'Flat', on: false);
        replies['EQGetLV2Band:$_parametric'] = _band(_parametric, _peq.name, on: command == load);
      }
    });
    expect(commands.where((c) => c == load || c == off), [load, load, off]);
  });
}
