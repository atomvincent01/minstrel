import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:minstrel/app_services.dart';
import 'package:minstrel/homes.dart';
import 'package:minstrel/widgets/rooms_section.dart';
import 'package:minstrel_core/minstrel_core.dart';

class _Homes extends Fake with ChangeNotifier implements Homes {
  SpeakerRooms now;
  final chosen = <List<int>>[];

  _Homes(this.now);

  @override
  Future<List<SpeakerRooms>> speakerRooms() async => [now];

  @override
  Future<SpeakerRooms> chooseRooms(SpeakerRooms rooms, List<int> on) async {
    chosen.add(on);
    return now = SpeakerRooms(rooms.homeId, rooms.player, rooms.serial, rooms.exclusive,
        [for (final r in rooms.rooms) Room(r.n, r.name, on.contains(r.n))]);
  }
}

class _App extends Fake implements AppServices {
  @override
  _Homes homes = _Homes(_switch(exclusive: true, on: [true, false, false]));
}

// AppServices.instance can be set once per test file.
final _app = _App();

MediaRenderer _renderer(String udn) {
  final device = UpnpDevice(
    udn: udn,
    friendlyName: 'CXNv2',
    manufacturer: null,
    modelName: null,
    deviceType: 'urn:schemas-upnp-org:device:MediaRenderer:1',
    location: Uri.parse('http://r/description.xml'),
    icons: const [],
    services: [
      UpnpService(
        serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
        serviceId: 'avt',
        controlUrl: Uri.parse('http://r/avt/control'),
        eventSubUrl: Uri.parse('http://r/avt/event'),
        scpdUrl: Uri.parse('http://r/avt/scpd.xml'),
      ),
    ],
  );
  final client = http.Client();
  return MediaRenderer.fromDevices([device], SoapClient(client), client)!;
}

SpeakerRooms _switch({required bool exclusive, required List<bool> on}) => SpeakerRooms('home', 'uuid:cxn', '42',
    exclusive, [for (final (i, name) in ['Living Room', 'Family Room', 'Basement'].indexed) Room(i + 1, name, on[i])]);

Future<_Homes> _pump(WidgetTester tester, SpeakerRooms rooms, {String udn = 'uuid:cxn'}) async {
  final homes = _app.homes = _Homes(rooms);
  final loader = RoomsLoader();
  addTearDown(loader.dispose);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(body: ListView(children: [RoomsSection(loader: loader, renderer: _renderer(udn))])),
  ));
  await loader.load();
  await tester.pump();
  return homes;
}

IconData _icon(WidgetTester tester, String room) => tester
    .widget<Icon>(find.descendant(of: find.widgetWithText(ListTile, room), matching: find.byType(Icon)))
    .icon!;

void main() {
  setUpAll(() => AppServices.instance = _app);
  testWidgets('one room at a time: radio buttons, a tap switches', (tester) async {
    final homes = await _pump(tester, _switch(exclusive: true, on: [false, true, false]));
    expect(_icon(tester, 'Family Room'), Icons.radio_button_checked);
    expect(_icon(tester, 'Basement'), Icons.radio_button_unchecked);

    await tester.tap(find.text('Basement'));
    await tester.pumpAndSettle();
    expect(homes.chosen, [
      [3],
    ]);
    expect(_icon(tester, 'Basement'), Icons.radio_button_checked);
    expect(_icon(tester, 'Family Room'), Icons.radio_button_unchecked);

    // The room already playing: nothing to do.
    await tester.tap(find.text('Basement'));
    await tester.pumpAndSettle();
    expect(homes.chosen, hasLength(1));
  });

  testWidgets('several rooms: checkboxes, a tap adds or takes away, never the last', (tester) async {
    final homes = await _pump(tester, _switch(exclusive: false, on: [false, true, false]));
    expect(_icon(tester, 'Family Room'), Icons.check_box);

    await tester.tap(find.text('Living Room'));
    await tester.pumpAndSettle();
    expect(_icon(tester, 'Living Room'), Icons.check_box);
    expect(_icon(tester, 'Family Room'), Icons.check_box);

    await tester.tap(find.text('Family Room'));
    await tester.pumpAndSettle();
    expect(_icon(tester, 'Family Room'), Icons.check_box_outline_blank);

    await tester.tap(find.text('Living Room'));
    await tester.pumpAndSettle();
    expect(homes.chosen, [
      [1, 2],
      [1],
    ]);
    expect(find.text('At least one room keeps playing.'), findsOneWidget);
  });

  testWidgets('another player shows no rooms', (tester) async {
    await _pump(tester, _switch(exclusive: true, on: [true, false, false]), udn: 'uuid:axiom');
    expect(find.text('Living Room'), findsNothing);
  });
}
