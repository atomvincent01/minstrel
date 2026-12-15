import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/boolean_preference.dart';
import 'package:minstrel/pages/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Preferences with AppPreferences {
  @override
  final SharedPreferences prefs;

  _Preferences(this.prefs);
}

void main() {
  for (final tablet in [false, true]) {
    testWidgets('larger mini player defaults and saved choices on a ${tablet ? 'tablet' : 'phone'}', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final settings = _Preferences(prefs);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 1;
      final size = tablet ? const Size(1024, 768) : const Size(844, 390);
      tester.view.physicalSize = size;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) => PreferenceSwitch(
        preference: settings.largerMiniPlayer(context),
        title: 'Larger mini player',
        subtitle: 'Show more information',
      )))));
      final toggle = find.byType(SwitchListTile);
      expect(tester.widget<SwitchListTile>(toggle).value, tablet);
      await tester.tap(find.text('Larger mini player'));
      await tester.pumpAndSettle();
      tester.view.physicalSize = size.flipped;
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, !tablet);
      await prefs.reload();
      final context = tester.element(toggle);
      final restored = _Preferences(prefs).largerMiniPlayer(context);
      addTearDown(restored.dispose);
      addTearDown(settings.largerMiniPlayer(context).dispose);
      expect(restored.value, !tablet);
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  testWidgets('download switches start off and save only their own choice', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    Future<void> openSettings({required bool preloading}) async {
      final settings = _Preferences(prefs);
      addTearDown(settings.preloadCellular.dispose);
      addTearDown(settings.parallelDownloads.dispose);
      addTearDown(settings.backgroundDownloads.dispose);
      await tester.pumpWidget(MaterialApp(home: Scaffold(
        body: DownloadSettings(preferences: settings, preloading: preloading),
      )));
    }

    Iterable<bool> switches() =>
        tester.widgetList<SwitchListTile>(find.byType(SwitchListTile)).map((tile) => tile.value);

    await openSettings(preloading: false);
    expect(switches(), [false]);
    expect(find.text('Parallel downloads'), findsNothing);
    await tester.tap(find.text('Continue downloads in background'));
    await tester.pumpAndSettle();
    expect(switches(), [true]);
    expect(prefs.containsKey('parallelDownloads'), isFalse);
    await prefs.reload();
    await openSettings(preloading: true);
    expect(switches(), [false, false, true]);
    await tester.tap(find.text('Parallel downloads'));
    await tester.pumpAndSettle();
    expect(switches(), [false, true, true]);
    await tester.tap(find.text('Continue downloads in background'));
    await tester.pumpAndSettle();
    expect(switches(), [false, true, false]);
    expect(prefs.getBool('backgroundDownloads'), isFalse);
    expect(prefs.containsKey('preloadCellular'), isFalse);
    await prefs.reload();
    await openSettings(preloading: false);
    expect(switches(), [false]);
    await openSettings(preloading: true);
    expect(switches(), [false, true, false]);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
}
