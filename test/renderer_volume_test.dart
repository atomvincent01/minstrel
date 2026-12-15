import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/playback/renderer_output.dart';
import 'package:minstrel_core/minstrel_core.dart';

class _Renderer extends Fake implements MediaRenderer {
  _Renderer(this.range, this.level, {this.unity});

  final VolumeRange? range;
  final int? unity;
  int? level;
  final sent = <int>[];

  @override
  String get udn => 'uuid:renderer';
  @override
  Future<VolumeRange?> volumeRange() async => range;
  @override
  int? get volumeUnity => unity;
  /// When set, a volume read waits for it, as a slow renderer would.
  Completer<void>? hold;
  @override
  Future<int?> volume() async {
    final read = level;
    await hold?.future;
    return read;
  }
  @override
  Future<void> setVolume(int v) async {
    sent.add(v);
    level = v;
  }
}

Future<RendererOutput> _output(_Renderer r) async {
  final out = RendererOutput(r);
  addTearDown(out.dispose);
  await out.readVolume();
  return out;
}

void main() {
  tearDown(() => RendererOutput.volumeOff.value = const {});

  test('a 0 to 30 scale fills the whole slider', () async {
    final r = _Renderer((min: 0, max: 30), 18);
    final out = await _output(r);
    expect(out.volume.value, 60);
    expect(out.volumeLevel, 18);

    out.setVolume(100);
    await pumpEventQueue();
    expect(r.sent, [30]);
    expect(out.volumeLevel, 30);
  });

  test('a button press moves a short scale by at least one level', () async {
    final r = _Renderer((min: 0, max: 30), 1);
    final out = await _output(r);
    out.stepVolume(1);
    await pumpEventQueue();
    expect(r.sent.single, greaterThan(1));
    out.stepVolume(-1);
    out.stepVolume(-1);
    await pumpEventQueue();
    expect(r.level, lessThan(r.sent.first));
  });

  test('a declared range gets a straight slider, a press a sixteenth of it', () async {
    final r = _Renderer((min: 0, max: 100), 41);
    final out = await _output(r);
    expect(out.toSlider(50), 0.5);
    expect(out.fromSlider(0.25), 25);
    out.stepVolume(1);
    await pumpEventQueue();
    expect(r.sent, [47]);
    expect(out.volume.value, 47);
  });

  test('no declared range: 0 to 100 with the low levels given most of the slider', () async {
    final r = _Renderer(null, 25);
    final out = await _output(r);
    expect(out.volume.value, 25);
    expect(out.toSlider(25), 0.5);
    out.setVolume(out.fromSlider(0.5));
    out.setVolume(out.fromSlider(1));
    await pumpEventQueue();
    expect(r.sent, [100]);
  });

  test('a scale that does not start at zero', () async {
    final r = _Renderer((min: 10, max: 20), 15);
    final out = await _output(r);
    expect(out.volume.value, 50);
    out.setVolume(0);
    await pumpEventQueue();
    expect(r.sent, [10]);
  });

  test('a single-point range means a fixed volume: no slider, nothing sent', () async {
    final r = _Renderer((min: 0, max: 0), 0);
    final out = await _output(r);
    expect(out.volume.value, isNull);
    out.setVolume(50);
    out.stepVolume(1);
    await pumpEventQueue();
    expect(r.sent, isEmpty);
  });

  test('volume control turned off hides the slider and sends nothing until back on', () async {
    final r = _Renderer((min: 0, max: 100), 41);
    final out = await _output(r);
    expect(out.volume.value, 41);

    RendererOutput.volumeOff.value = {r.udn};
    expect(out.volume.value, isNull);
    out.setVolume(80);
    out.stepVolume(1);
    await pumpEventQueue();
    expect(r.sent, isEmpty);

    RendererOutput.volumeOff.value = const {};
    await pumpEventQueue();
    expect(out.volume.value, 41);
  });

  test('an OpenHome unity level is marked, and known when reached', () async {
    final r = _Renderer((min: 0, max: 80), 40, unity: 60);
    final out = await _output(r);
    expect(out.unity, 75);
    expect(out.atUnity, isFalse);
    out.setVolume(75);
    await pumpEventQueue();
    expect(r.sent, [60]);
    expect(out.atUnity, isTrue);
  });

  test('no unity without a report', () async {
    final out = await _output(_Renderer((min: 0, max: 100), 100));
    expect(out.unity, isNull);
    expect(out.atUnity, isFalse);
  });

  test('while watched, a change made on the renderer shows up', () async {
    final r = _Renderer((min: 0, max: 100), 41);
    final out = await _output(r);
    final unwatch = out.watchVolume(every: const Duration(milliseconds: 10));
    r.level = 55; // the knob
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(out.volume.value, 55);
    unwatch();
    // A poll that fired just before unwatch may still be reading.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    r.level = 70;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(out.volume.value, 55);
    expect(r.sent, isEmpty);
  });

  test('a read that started before a change here does not undo it', () async {
    final r = _Renderer((min: 0, max: 100), 41);
    final out = await _output(r);
    r.hold = Completer<void>();
    final reading = out.readVolume(); // reads 41, then waits
    await pumpEventQueue();
    out.setVolume(60);
    await pumpEventQueue();
    r.hold!.complete();
    await reading;
    expect(out.volume.value, 60);
    expect(r.level, 60);
  });
}
