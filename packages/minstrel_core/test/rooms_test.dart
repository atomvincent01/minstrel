import 'package:minstrel_core/minstrel_core.dart';
import 'package:test/test.dart';

void main() {
  SpeakerRooms rooms(bool exclusive, List<bool> on) => SpeakerRooms('h', 'uuid:cxn', '42', exclusive,
      [for (var i = 0; i < on.length; i++) Room(i + 1, 'Room ${i + 1}', on[i])]);

  test('parses a launchpad answer', () {
    final list = SpeakerRooms.listFromJson('home', {
      'switches': [
        {
          'player': 'uuid:cxn', 'serial': '000208310', 'exclusive': true,
          'zones': [
            {'n': 1, 'name': 'Living Room', 'on': false},
            {'n': 2, 'name': 'Family Room', 'on': true},
          ],
        },
      ],
    });
    expect(list, hasLength(1));
    final s = list.single;
    expect([s.homeId, s.player, s.serial, s.exclusive], ['home', 'uuid:cxn', '000208310', true]);
    expect([for (final r in s.rooms) '${r.n} ${r.name} ${r.on}'], ['1 Living Room false', '2 Family Room true']);
    expect(s.feeds(['uuid:other', 'uuid:cxn']), isTrue);
    expect(SpeakerRooms.listFromJson('home', null), isEmpty);
  });

  test('one room at a time: a tap switches', () {
    expect(rooms(true, [false, true, false]).afterTap(3), [3]);
    expect(rooms(true, [false, true, false]).afterTap(2), isNull);
  });

  test('several rooms: a tap adds or takes away, never the last', () {
    expect(rooms(false, [false, true, false]).afterTap(1), [1, 2]);
    expect(rooms(false, [true, true, false]).afterTap(1), [2]);
    expect(rooms(false, [false, true, false]).afterTap(2), isNull);
  });

  test('info says whether this device may choose rooms', () {
    expect(LaunchpadInfo.fromJson({'rooms': true}).rooms, isTrue);
    expect(LaunchpadInfo.fromJson({}).rooms, isFalse);
  });
}
