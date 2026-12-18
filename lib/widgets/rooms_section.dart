import 'dart:async';

import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';

/// The speaker switches behind players, read once when a "Play on" list
/// opens, so its ticks show the switch as it is now: someone may have used
/// its buttons or the Audioflow app in between.
class RoomsLoader extends ChangeNotifier {
  List<SpeakerRooms> _switches = const [];
  bool _disposed = false;

  /// The rooms of the player [renderer], if a speaker switch is behind it.
  SpeakerRooms? of(MediaRenderer renderer) {
    final udns = {renderer.udn, for (final p in renderer.parts) p.udn};
    for (final s in _switches) {
      if (s.feeds(udns)) return s;
    }
    return null;
  }

  Future<void>? _loading;
  DateTime? _loaded;

  /// Reads the switches; with [ifOlderThan], only when the last reading is
  /// older than that. Homes report every change of connection, and the
  /// launchpad needn't be asked each time.
  Future<void> load({Duration? ifOlderThan}) {
    final last = _loaded;
    if (ifOlderThan != null && last != null && DateTime.now().difference(last) < ifOlderThan) {
      return Future.value();
    }
    return _loading ??= () async {
      try {
        final found = await AppServices.instance.homes.speakerRooms();
        _loaded = DateTime.now();
        if (_disposed) return;
        _switches = found;
        notifyListeners();
      } finally {
        _loading = null;
      }
    }();
  }

  void _replace(SpeakerRooms now) {
    _switches = [
      for (final s in _switches)
        if (s.homeId == now.homeId && s.serial == now.serial) now else s,
    ];
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// The rooms under a player in a "Play on" list: in one-room mode a tap
/// moves the music to that room; otherwise it adds or takes away a room.
class RoomsSection extends StatefulWidget {
  final RoomsLoader loader;
  final MediaRenderer renderer;

  const RoomsSection({super.key, required this.loader, required this.renderer});

  @override
  State<RoomsSection> createState() => _RoomsSectionState();
}

class _RoomsSectionState extends State<RoomsSection> {
  /// The room being switched; the switch takes a moment to answer.
  int? _busy;

  Future<void> _tap(SpeakerRooms rooms, Room room) async {
    final on = rooms.afterTap(room.n);
    if (on == null) {
      if (!rooms.exclusive && room.on) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(const SnackBar(content: Text('At least one room keeps playing.')));
      }
      return;
    }
    setState(() => _busy = room.n);
    try {
      widget.loader._replace(await AppServices.instance.homes.chooseRooms(rooms, on));
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text('Couldn\'t switch rooms: ${describeFailure(e)}')));
      }
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.loader,
        builder: (context, _) {
          final rooms = widget.loader.of(widget.renderer);
          if (rooms == null || rooms.rooms.isEmpty) return const SizedBox.shrink();
          final scheme = Theme.of(context).colorScheme;
          IconData icon(Room r) => rooms.exclusive
              ? (r.on ? Icons.radio_button_checked : Icons.radio_button_unchecked)
              : (r.on ? Icons.check_box : Icons.check_box_outline_blank);
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final r in rooms.rooms)
                ListTile(
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  contentPadding: const EdgeInsetsDirectional.only(start: 56, end: 16),
                  enabled: _busy == null,
                  leading: _busy == r.n
                      ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                      : Icon(icon(r), size: 20, color: r.on ? scheme.primary : null),
                  title: Text(r.name),
                  onTap: () => unawaited(_tap(rooms, r)),
                ),
            ],
          );
        },
      );
}
