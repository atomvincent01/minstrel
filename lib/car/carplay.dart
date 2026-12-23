import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../cache/artwork_cache.dart';
import '../playback/audio_handler.dart';
import 'car_library.dart';

/// CarPlay's screens are native templates (ios/Runner/CarPlay*.swift); they
/// read the same [CarLibrary] as Android Auto over this channel.
class CarPlayBridge {
  static const _channel = MethodChannel('org.minstrelplayer/carplay');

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
        return [for (final n in await car.children(id, pageSize: limit)) _encode(n)];
      case 'play':
        await car.play(args['id'] as String);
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

  static Map<String, Object?> _encode(CarNode n) => {
        'id': n.id,
        'title': n.title,
        'subtitle': n.subtitle,
        'art': artworkCache.carUrl(n.art, placeholder: n.placeholder)?.toString(),
        'current': n.current,
        'browsable': n.browsable,
        'playable': n.playable,
      };
}
