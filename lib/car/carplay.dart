import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../cache/artwork_cache.dart';
import '../playback/audio_handler.dart';
import '../widgets/fast_scroll.dart';
import 'car_library.dart';

/// CarPlay's screens are native templates (ios/Runner/CarPlay*.swift); they
/// read the same [CarLibrary] as Android Auto over this channel.
class CarPlayBridge {
  static const _channel = MethodChannel('org.minstrelplayer/carplay');

  // The thumbnail proxy only keeps a bounded number of registrations.
  // Keep the sources in Dart until CarPlay selects a range to display.
  final _artwork = <String, Map<String, CarNode>>{};

  final CarLibrary car;
  final MinstrelAudioHandler player;

  /// Whether the shuffle and repeat buttons are offered; CarPlay's Now
  /// Playing shows them only when the app adds them.
  final ValueListenable<bool> modes;

  CarPlayBridge(this.car, this.player, this.modes);

  Future<void> start() async {
    _channel.setMethodCallHandler(_handle);
    car.changed.listen((id) => _channel.invokeMethod('changed', id).catchError((Object _) {}));
    void sendModes() => _channel.invokeMethod('modes', modes.value).catchError((Object _) {});
    modes.addListener(sendModes);
    sendModes();
    // CarPlay may have connected first and be waiting for this.
    await _channel.invokeMethod('ready');
  }

  Future<Object?> _handle(MethodCall call) async {
    final args = (call.arguments as Map?) ?? const {};
    switch (call.method) {
      case 'roots':
        return [for (final n in car.roots()) _encode(n)];
      case 'children':
        final id = args['id'] as String;
        final limit = id == CarLibrary.queue ? args['limit'] as int? : null;
        final rows = await car.children(id, pageSize: limit, complete: true);
        final folder = args['folder'] as String?;
        if (folder != null) {
          _artwork[folder] = {for (final n in rows) if (n.art != null || n.placeholder != null) n.id: n};
        }
        return [for (final n in rows) _encode(n, deferArt: folder != null)];
      case 'artwork':
        final sources = _artwork[args['folder']];
        return {
          for (final id in args['ids'] as List)
            if (sources?[id] case final node?) id: ?_artUrl(node),
        };
      case 'closeFolder':
        _artwork.remove(args['folder']);
        return null;
      case 'play':
        await car.play(args['id'] as String, complete: true);
        return null;
      case 'repeat':
        await player.cycleRepeat();
        return null;
      case 'shuffle':
        await player.toggleShuffle();
        return null;
    }
    throw MissingPluginException(call.method);
  }

  static String? _artUrl(CarNode n) => artworkCache.carUrl(n.art, placeholder: n.placeholder)?.toString();

  static Map<String, Object?> _encode(CarNode n, {bool deferArt = false}) => {
        'id': n.id,
        'title': n.title,
        // Preserve the server menu's promoted shortcuts and track order.
        if (n.browsable && n.placeholder == null) 'indexKey': fastScrollKey(n.title),
        'subtitle': n.subtitle,
        if (!deferArt) 'art': _artUrl(n),
        'current': n.current,
        'browsable': n.browsable,
        'playable': n.playable,
      };
}
