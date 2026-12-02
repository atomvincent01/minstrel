import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/playback/audio_handler.dart';
import 'package:minstrel_core/minstrel_core.dart';

QueueEntry entry(String n, {String host = 'server'}) {
  final uri = Uri.parse('http://$host/$n.flac');
  final item = DidlItem(
      id: n, parentId: '0', title: n, upnpClass: 'object.item.audioItem.musicTrack',
      artists: const [], creators: const [], album: null, genre: null, date: null,
      albumArt: null, rawXml: '<item id="$n"/>', resources: [DidlResource(uri: uri)], trackNumber: null);
  return QueueEntry(item, DidlResource(uri: uri));
}

List<String> ids(List<QueueEntry> l) => [for (final e in l) e.item.id];

void main() {
  group('going back from shuffled', () {
    test('puts the entries back in the order from before', () {
      final a = entry('a'), b = entry('b'), c = entry('c');
      expect(ids(matchOrder([a, b, c], [c, a, b])), ['a', 'b', 'c']);
    });

    test('drops what was removed meanwhile and keeps what is left over last', () {
      final a = entry('a'), b = entry('b'), c = entry('c'), d = entry('d');
      expect(ids(matchOrder([a, b, c], [d, c, a])), ['a', 'c', 'd']);
    });

    test('follows entries made anew for another output by their item', () {
      final a = entry('a'), b = entry('b');
      final a2 = QueueEntry(a.item, DidlResource(uri: Uri.parse('http://relay/a')));
      final b2 = QueueEntry(b.item, DidlResource(uri: Uri.parse('http://relay/b')));
      expect(matchOrder([a, b], [b2, a2]).map((e) => e.resource.uri.host), ['relay', 'relay']);
      expect(ids(matchOrder([a, b], [b2, a2])), ['a', 'b']);
    });

    test('keeps a track queued twice twice', () {
      final a = entry('a'), b = entry('b');
      final again = QueueEntry(a.item, a.resource);
      expect(ids(matchOrder([a, b, again], [again, b, a])), ['a', 'b', 'a']);
    });
  });

  test('a change of repeat or shuffle is sent, though nothing else changed', () {
    final t = DateTime(2026, 12, 2);
    PlaybackState s({AudioServiceRepeatMode r = AudioServiceRepeatMode.none, bool shuffled = false}) =>
        PlaybackState(
          playing: true,
          updateTime: t,
          repeatMode: r,
          shuffleMode: shuffled ? AudioServiceShuffleMode.all : AudioServiceShuffleMode.none,
        );
    expect(onlyTimePassed(s(), s(r: AudioServiceRepeatMode.one)), isFalse);
    expect(onlyTimePassed(s(), s(shuffled: true)), isFalse);
  });
}
