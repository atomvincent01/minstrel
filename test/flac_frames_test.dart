import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/cache/flac_frames.dart';

// Stereo, 16-bit. Fixed vectors keep expected checksums independent of the
// reader and writer. The two full frames encode different constant samples.
const flacFirst = [0xff, 0xf8, 0x7a, 0x18, 0, 0x12, 0xbf, 0xe9, 0, 0, 1, 0, 0, 11, 0x2b, 0x39];
const flacSecond = [0xff, 0xf8, 0x7a, 0x18, 1, 0x12, 0xbf, 0x82, 0, 0, 2, 0, 0, 12, 0x9a, 0x8c];
const flacTail = [0xff, 0xf8, 0x6a, 0x18, 0, 0x6e, 0x88, 0, 0, 3, 0, 0, 13, 0xa5, 0x1a];
const _cdFrame = [0xff, 0xf8, 0x79, 0x18, 0, 0x11, 0x39, 0xeb, 0, 0, 5, 0, 0, 15, 0xd0, 7];

List<int> flacChunk(List<int> frames, {int rate = 48000, int block = 4800, int samples = 0}) {
  final metadata = ByteData(48)
    ..setUint32(0, 0x664c6143)
    ..setUint32(4, 34)
    ..setUint16(8, block)
    ..setUint16(10, block)
    ..setUint32(18, (rate << 12) | 0x2f0)
    ..setUint32(22, samples)
    ..setUint32(42, 0x81000002); // Final padding block.
  return [...metadata.buffer.asUint8List(), ...frames];
}

Stream<FlacFrame> _frames(Iterable<List<int>> files) async* {
  for (final bytes in files) {
    yield* scanFlac(Stream.value(bytes));
  }
}

void main() {
  final pair = flacChunk([...flacFirst, ...flacSecond], samples: 9600);
  final full = flacChunk(flacFirst);
  final tail = flacChunk(flacTail);
  final cd = flacChunk(_cdFrame, rate: 44100, block: 4410);

  test('a fragmented first frame can play before any more audio arrives', () async {
    Stream<List<int>> growing() async* {
      yield full.sublist(0, 53);
      yield full.sublist(53);
      fail('Read past the first frame');
    }

    final joined = joinFlac(scanFlac(growing()));
    expect(await joined.skip(1).first, flacFirst);
  });

  test('fragmented input keeps header bytes, frame offsets and sample positions', () async {
    late FlacHeader header;
    final stream = Stream.fromIterable(pair.map((b) => [b]));
    final frames = await scanFlac(stream, onHeader: (h) => header = h).toList();
    expect(header.bytes, pair.take(48));
    expect(header.streamInfo, pair.sublist(8, 42));
    expect(header.firstFrameOffset, 48);
    expect((header.sampleRate, header.channels, header.bitsPerSample, header.blockSize), (48000, 2, 16, 4800));
    expect(frames.map((f) => (f.offset, f.number, f.startSample, f.samples)), [(48, 0, 0, 4800), (64, 1, 4800, 4800)]);
    expect(frames.last.position, const Duration(milliseconds: 100));
    expect(frames.last.bytes, flacSecond);
    expect((await scanFlac(Stream.value(cd)).single).samples, 4410);
  });

  test('joins once, keeps encoded samples and patches the exact final sample count', () async {
    final parts = await joinFlac(_frames([pair, tail])).toList();
    expect(parts, hasLength(4));
    expect(parts[1], flacFirst);
    expect(parts[2], flacSecond);
    expect(parts[3], [0xff, 0xf8, 0x6a, 0x18, 2, 0x6e, 0xa2, 0, 0, 3, 0, 0, 13, 0x81, 0x7a]);
    final header = await readFlacHeader(Stream.value(parts.first));
    expect(header.firstFrameOffset, 42);
    expect(header.totalSamples, 0);
    expect(header.bytes.sublist(26), everyElement(0));
    parts[0] = flacWithTotalSamples(header.bytes, 9711);
    final frames = await scanFlac(Stream.fromIterable(parts)).toList();
    expect(frames.last.header.totalSamples, 9711);
    expect(frames.last.startSample, 9600);
    expect(frames.last.samples, 111);
  });

  test('reads a single cached frame at its source index and starts a fresh stream there', () async {
    final header = await readFlacHeader(Stream.value(pair));
    final frame = FlacFrame.fromBytes(header, 1, Uint8List.fromList(flacSecond));
    expect(frame.startSample, 4800);
    final joined = joinFlac(Stream.fromIterable([frame, await _frames([tail]).single]), totalSamples: 4911);
    final frames = await scanFlac(joined).toList();
    expect(frames, hasLength(2));
    expect(frames.first.header.totalSamples, 4911);
    expect(frames.first.bytes, [0xff, 0xf8, 0x7a, 0x18, 0, 0x12, 0xbf, 0xe9, 0, 0, 2, 0, 0, 12, 0x97, 0x28]);
    expect(frames.last.startSample, 4800);
    expect(frame.bytes, flacSecond);
    for (final bytes in [flacFirst, flacSecond.sublist(1), flacSecond.sublist(0, 10), [...flacSecond, 0]]) {
      expect(() => FlacFrame.fromBytes(header, 1, Uint8List.fromList(bytes)), throwsFormatException);
    }
  });

  test('new frame number grows beyond one byte and both CRCs change', () async {
    final joined = joinFlac(_frames(List.filled(129, full)));
    final frame = await scanFlac(joined).last;
    expect(frame.number, 128);
    expect(frame.bytes, [0xff, 0xf8, 0x7a, 0x18, 0xc2, 0x80, 0x12, 0xbf, 0xad, 0, 0, 1, 0, 0, 11, 0x10, 0x16]);
  });

  test('walks fixed and LPC residuals and ignores sync bytes inside a verbatim channel', () async {
    const predictors = [
      0xff, 0xf8, 0x6a, 0xa8, 0, 15, 0x42, 0x12, 0, 0, 0, 0x3f, 0xff, 0xa0, 0, 0, 4, 10, 31, 0, 0x34, 0x7a,
    ];
    const verbatim = [
      0xff, 0xf8, 0x6a, 0x18, 0, 15, 0xa8, 2, 0xff, 0xf8, 0x7a, 0x18, 0, 0, 1, 1, 1, 2, 2, 2,
      0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 0, 0, 0, 0xea, 0x3b,
    ];
    for (final bytes in [predictors, verbatim]) {
      final frame = await scanFlac(Stream.value(flacChunk(bytes))).single;
      expect(frame.samples, 16);
      expect(frame.bytes, bytes);
    }
  });

  test('rejects invalid metadata, frame order, CRCs, truncation and short interior frames', () async {
    for (final bytes in [
      <int>[], [...full]..[0] = 0, [...full]..[7] = 33, [...full]..[11] = 1,
      [...full]..[55] ^= 1, [...full]..[58] ^= 1, [...full]..removeLast(),
      [...full]..[49] = 0xf9, flacChunk(flacSecond), flacChunk([...flacTail, ...flacSecond]),
      flacChunk(flacFirst, samples: 4801), flacChunk(flacFirst, rate: 44100),
    ]) {
      await expectLater(scanFlac(Stream.value(bytes)).drain<void>(), throwsFormatException);
    }
  });

  test('rejects short interior blocks, format changes and incorrect total samples', () async {
    for (final files in [[tail, full], [full, cd]]) {
      final emitted = <List<int>>[];
      await expectLater(joinFlac(_frames(files)).forEach(emitted.add), throwsFormatException);
      expect(emitted, hasLength(2), reason: 'One header and the first frame only');
    }
    for (final samples in [4700, 4900]) {
      await expectLater(joinFlac(_frames([full]), totalSamples: samples).drain<void>(), throwsFormatException);
    }
  });
}
