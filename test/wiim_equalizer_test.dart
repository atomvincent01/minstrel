import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/homes.dart';
import 'package:minstrel/pages/now_playing_page.dart';
import 'package:minstrel/playback/renderer_output.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'library_fixtures.dart';

class _Homes extends Fake with ChangeNotifier implements Homes {}

class _Services extends Fake with AppPreferences implements AppServices {
  @override
  final _Homes homes = _Homes();
  @override
  final LibraryTestPlayer player = LibraryTestPlayer();
  @override
  final SharedPreferences prefs;

  _Services(this.prefs);
}

class _Speaker extends Fake implements MediaRenderer {
  @override
  QueueStrategy strategy = QueueStrategy.wiim;
  @override
  final name = 'Living room';
  @override
  final udn = 'uuid:speaker';
  @override
  Future<VolumeRange?> volumeRange() async => (min: 0, max: 100);
  @override
  int? get volumeUnity => null;
  @override
  Future<int?> volume() async => 25;
}

const _graphic = (kind: WiiMEqKind.graphic, name: 'Jazz');
const _parametric = (kind: WiiMEqKind.parametric, name: 'Jazz');
const _off = (kind: WiiMEqKind.off, name: '');

class _Output extends RendererOutput {
  _Output() : super(_Speaker());

  @override
  bool canSelectEq = true;
  var options = [_graphic, _parametric, _off];
  final requests = <WiiMEq>[];
  bool accept = true;

  @override
  Future<List<WiiMEq>> eqPresets() async => options;

  @override
  Future<bool> selectEq(WiiMEq eq) async {
    requests.add(eq);
    if (accept) musicEq.value = eq;
    return accept;
  }
}

void main() {
  late LibraryTestPlayer player;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final services = _Services(await SharedPreferences.getInstance());
    AppServices.instance = services;
    player = services.player;
    addTearDown(player.dispose);
    addTearDown(services.homes.dispose);
  });

  Future<_Output> show(WidgetTester tester) async {
    final output = _Output();
    addTearDown(output.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(360, 640));
    player.lastPlayedOnRenderer = false;
    player.outputListenable.value = output;
    player.mediaItem.add(const MediaItem(id: '1', title: 'First', extras: {'format': 'FLAC 24/96'}));
    await tester.pumpWidget(const MaterialApp(home: NowPlayingPage()));
    await tester.pumpAndSettle();
    return output;
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  const platforms = TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android});
  testWidgets('Now Playing distinguishes graphic and parametric presets with the same name', (tester) async {
    final output = await show(tester);
    expect(find.byIcon(Icons.equalizer), findsNothing);
    output.musicEq.value = _graphic;
    await tester.pump();
    await tap(tester, find.text('EQ · Jazz'));
    expect(find.text('Graphic EQ'), findsOneWidget);
    expect(find.text('Parametric EQ'), findsOneWidget);
    final jazz = find.widgetWithText(ListTile, 'Jazz');
    expect(find.descendant(of: jazz.first, matching: find.byIcon(Icons.check)), findsOneWidget);
    await tap(tester, jazz.last);
    expect(output.requests, [_parametric]);
    await tap(tester, find.text('EQ · Jazz'));
    expect(find.descendant(of: jazz.last, matching: find.byIcon(Icons.check)), findsOneWidget);
    await tap(tester, jazz.last);
    expect(output.requests, [_parametric]);
    await tap(tester, find.text('EQ · Jazz'));
    await tap(tester, find.text('Off'));
    expect(output.requests, [_parametric, _off]);
    expect(find.text('EQ · Off'), findsOneWidget);

    await tester.binding.setSurfaceSize(const Size(640, 360));
    output.musicEq.value = (kind: WiiMEqKind.graphic, name: 'A very long custom preset for the living room');
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('25')).bottom, lessThanOrEqualTo(360));
    expect(find.textContaining('EQ · A very long'), findsOneWidget);
  }, variant: platforms);

  testWidgets('an input change while choosing leaves the saved EQ read-only', (tester) async {
    final output = await show(tester);
    output.musicEq.value = _graphic;
    await tester.pump();
    await tap(tester, find.text('EQ · Jazz'));
    output.canSelectEq = false;
    player.lastPlayedOnRenderer = true;
    player.report(0, playing: false);
    await tester.pumpAndSettle();
    await tap(tester, find.text('Off'));
    expect(output.requests, isEmpty);
    expect(find.text('Saved EQ · Jazz'), findsOneWidget);
    expect(find.byIcon(Icons.equalizer), findsNothing);
    (output.renderer as _Speaker).strategy = QueueStrategy.avTransport;
    output.musicEq.value = _off;
    await tester.pump();
    expect(find.textContaining('Saved EQ'), findsNothing);
  }, variant: platforms);

  testWidgets('unavailable choices and failed selections retain the confirmed name', (tester) async {
    final output = await show(tester);
    output.musicEq.value = _graphic;
    output.options = [];
    await tester.pump();
    await tap(tester, find.text('EQ · Jazz'));
    expect(find.text('Could not load EQ presets.'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    output.options = [_graphic, (kind: WiiMEqKind.parametric, name: 'Night')];
    output.accept = false;
    await tap(tester, find.text('EQ · Jazz'));
    expect(find.text('Off'), findsNothing);
    await tap(tester, find.text('Night'));
    expect(find.text('Could not change EQ preset.'), findsOneWidget);
    expect(find.text('EQ · Jazz'), findsOneWidget);
    expect(output.musicEq.value, _graphic);
  }, variant: platforms);
}
