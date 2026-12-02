// Shows shuffle and repeat on a simulator, with the CarPlay window open:
// plays an album from a server on the LAN on this device, muted, and turns
// the modes on step by step, asking the host for a capture at each (see
// tool/screenshots.sh, which runs it with this file in place of the
// screenshots test). Then it keeps playing for a while to be looked at.
//   SERVER: part of the server's name to use (default: the first found).
//   HOLD: seconds to keep playing at the end (default 600).
//   WAIT: seconds to wait once playing, before the first step (default 0),
//     to switch the car screen to Now Playing.
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/main.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:path_provider/path_provider.dart';

const serverPart = String.fromEnvironment('SERVER');
const hold = int.fromEnvironment('HOLD', defaultValue: 600);
const wait = int.fromEnvironment('WAIT');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('shuffle and repeat', (tester) async {
    await AppServices.init();
    final app = AppServices.instance;
    await app.player.localOutput.setVolume(0);
    await app.shuffleAndRepeat.setEnabled(true);
    await app.player.setShuffleMode(AudioServiceShuffleMode.none);
    await app.player.setRepeatMode(AudioServiceRepeatMode.none);
    await tester.pumpWidget(const MinstrelApp());

    MediaServer? server() => app.registry.servers
        .where((s) => s.via == null && (serverPart.isEmpty || s.name.contains(serverPart)))
        .firstOrNull;
    expect(await _pumpUntil(tester, () => server() != null, timeout: const Duration(seconds: 30)), isTrue,
        reason: 'no server on the LAN');
    final items = await _firstAlbum(server()!.contentDirectory);
    expect(items.length, greaterThan(3), reason: 'no album found on ${server()!.name}');

    await app.player.playItems(items, 0);
    await _pumpUntil(tester, () => app.player.playbackState.value.playing, timeout: const Duration(seconds: 30));
    await _settle(tester, seconds: 2);
    final mini = find.byKey(const ValueKey('mini-player'));
    if (mini.evaluate().isNotEmpty) await tester.tap(mini);
    await _settle(tester, seconds: 3);
    if (wait > 0) {
      debugPrint('waiting $wait s');
      await _settle(tester, seconds: wait);
    }
    await shot(tester, '1-off');

    await tester.tap(find.byTooltip('Shuffle'));
    await _settle(tester, seconds: 3);
    await shot(tester, '2-shuffle');

    await tester.tap(find.byTooltip('Repeat'));
    await _settle(tester, seconds: 3);
    await shot(tester, '3-repeat-all');

    await tester.tap(find.byTooltip('Repeat all; tap for repeat one'));
    await _settle(tester, seconds: 3);
    await shot(tester, '4-repeat-one');

    debugPrint('holding for $hold s');
    await _settle(tester, seconds: hold);
    await app.player.stop();
  }, timeout: const Timeout(Duration(minutes: 30)));
}

/// The first container, going down the first branch each time, that holds
/// tracks.
Future<List<DidlItem>> _firstAlbum(ContentDirectory cd) async {
  var id = '0';
  for (var depth = 0; depth < 8; depth++) {
    final r = await cd.browse(id, count: 50);
    final items = r.objects.whereType<DidlItem>().toList();
    if (items.length > 3) return items;
    final next = r.objects.whereType<DidlContainer>().firstOrNull;
    if (next == null) break;
    id = next.id;
  }
  return const [];
}

/// Asks the host for a capture and waits for it.
Future<void> shot(WidgetTester tester, String name) async {
  final dir = await getApplicationDocumentsDirectory();
  final request = File('${dir.path}/shot-request');
  final done = File('${dir.path}/shot-done');
  if (done.existsSync()) done.deleteSync();
  request.writeAsStringSync(name);
  debugPrint('screenshot: $name');
  final ok = await _pumpUntil(tester, done.existsSync, timeout: const Duration(seconds: 30));
  expect(ok, isTrue, reason: 'no capture of $name');
  done.deleteSync();
}

Future<void> _settle(WidgetTester tester, {int seconds = 1}) async {
  for (var i = 0; i < seconds * 5; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Future<bool> _pumpUntil(WidgetTester tester, bool Function() done,
    {Duration timeout = const Duration(seconds: 20)}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 200));
    if (done()) return true;
  }
  return false;
}
