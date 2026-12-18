// Store screenshots from one's own library, without a launchpad: the welcome
// screen's choice, the servers, a search, an album, Now Playing, track info
// and the players. Nothing is sent to a player. Run by tool/screenshots.sh:
//   tool/screenshots.sh <udid> <dir> --dart-define=SERVER="MinimServer[minim]" \
//     --dart-define=QUERY=Shostakovich --dart-define=ALBUM="Arnold Katz: Shostakovich Symphony No 15"
// with integration_test/store_shots_test.dart as SHOTS_TEST.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/main.dart';

import 'screenshots_test.dart' show shot;

const serverName = String.fromEnvironment('SERVER');
const query = String.fromEnvironment('QUERY');
const albumName = String.fromEnvironment('ALBUM');
const listener = String.fromEnvironment('LISTENER', defaultValue: 'Classical');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('store screenshots', (tester) async {
    await AppServices.init();
    final app = AppServices.instance;
    await app.player.localOutput.setVolume(0);
    await tester.pumpWidget(const MinstrelApp());

    await _pumpUntil(tester, () => find.text(serverName).evaluate().isNotEmpty || find.text('Continue').evaluate().isNotEmpty);
    if (find.text('Continue').evaluate().isNotEmpty) {
      await tester.tap(find.text(listener));
      await _settle(tester);
      await tester.tap(find.text('Continue'));
    }
    await _pumpUntil(tester, () => find.text(serverName).evaluate().isNotEmpty && app.registry.renderers.isNotEmpty);
    await _settle(tester, seconds: 3);
    await shot(tester, 'servers');

    await tester.tap(find.text(serverName).first);
    await _pumpUntil(tester, () => find.byTooltip('Search $serverName').evaluate().isNotEmpty);
    await _settle(tester, seconds: 2);
    await tester.tap(find.byTooltip('Search $serverName'));
    await _settle(tester);
    await tester.enterText(find.byType(TextField).first, query);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await _pumpUntil(tester, () => find.text(albumName).evaluate().isNotEmpty, timeout: const Duration(seconds: 30));
    await _settle(tester, seconds: 4);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    FocusManager.instance.primaryFocus?.unfocus();
    await _settle(tester, seconds: 2);
    await shot(tester, 'search');

    await tester.tap(find.text(albumName).first);
    await _pumpUntil(tester, () => find.byTooltip('Play all').evaluate().isNotEmpty);
    await _settle(tester, seconds: 3);
    await tester.tap(find.byTooltip('Play all'));
    // Until it is really playing, not just loading.
    await _pumpUntil(tester, () => app.player.playbackState.value.position > const Duration(seconds: 20),
        timeout: const Duration(seconds: 60));
    await _settle(tester, seconds: 2);
    await shot(tester, 'album');

    // On the cover at its left: on wide screens the middle of the mini
    // player is its seek bar.
    await tester.tapAt(tester.getTopLeft(find.byKey(const ValueKey('mini-player'))) + const Offset(30, 30));
    await _settle(tester, seconds: 4);
    await shot(tester, 'playing');

    await tester.tap(find.byTooltip('Track info'));
    await _settle(tester, seconds: 2);
    await shot(tester, 'info');
    Navigator.of(tester.element(find.text('Composer').last)).pop();
    await _settle(tester, seconds: 2);

    await tester.tap(find.text('This device').last);
    await _settle(tester, seconds: 3);
    await shot(tester, 'playon');

    await app.player.stop();
  });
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
