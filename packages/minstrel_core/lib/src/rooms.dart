/// Rooms of a player behind a speaker switch, as a launchpad reports them
/// (`GET /api/rooms`). The switch sits between the player and the speakers
/// in several rooms; choosing rooms decides where the player is heard.
library;

/// One room: a pair of speakers on the switch. [n] is the switch's zone
/// number, from 1.
class Room {
  final int n;
  final String name;
  final bool on;

  const Room(this.n, this.name, this.on);
}

class SpeakerRooms {
  /// The paired home whose launchpad controls the switch.
  final String homeId;

  /// UPnP UDN of the player feeding the switch.
  final String player;
  final String serial;

  /// One room at a time: choosing one switches the others off.
  final bool exclusive;
  final List<Room> rooms;

  const SpeakerRooms(this.homeId, this.player, this.serial, this.exclusive, this.rooms);

  static SpeakerRooms fromJson(String homeId, Map<String, dynamic> j) => SpeakerRooms(
        homeId,
        j['player'] as String? ?? '',
        j['serial'] as String? ?? '',
        j['exclusive'] == true,
        [
          for (final z in (j['zones'] as List? ?? const []).cast<Map<String, dynamic>>())
            Room(z['n'] as int, z['name'] as String? ?? 'Room ${z['n']}', z['on'] == true),
        ],
      );

  /// Every switch in a `/api/rooms` answer.
  static List<SpeakerRooms> listFromJson(String homeId, Object? body) => [
        for (final s in ((body as Map?)?['switches'] as List? ?? const []).cast<Map<String, dynamic>>())
          fromJson(homeId, s),
      ];

  /// Whether this switch is fed by a player with one of these UDNs.
  bool feeds(Iterable<String> udns) => udns.contains(player);

  /// The rooms to have on after a tap on room [n]: in one-room mode only
  /// that room; otherwise it is added or taken away. Null when nothing
  /// would change, or when it would leave no room playing.
  List<int>? afterTap(int n) {
    final on = [for (final r in rooms) if (r.on) r.n];
    if (exclusive) return on.length == 1 && on.single == n ? null : [n];
    final next = on.contains(n) ? [for (final x in on) if (x != n) x] : [...on, n]..sort();
    return next.isEmpty ? null : next;
  }
}
