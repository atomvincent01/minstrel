import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

/// A minimal AVTransport renderer behind a MockClient. [finishTrack]
/// simulates the current track ending: with a next URI set it moves on
/// gaplessly, otherwise it stops.
class FakeRenderer {
  String state = 'NO_MEDIA_PRESENT';
  String? current;
  String? next;
  String position = '0:00:10';
  String duration = '0:03:00';
  final calls = <String>[];
  Future<http.Response?> Function(String action)? beforeAction;

  static http.Response transitionUnavailable() => http.Response(
      '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><detail>'
      '<UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>701</errorCode>'
      '<errorDescription>Transition not available</errorDescription></UPnPError>'
      '</detail></s:Fault></s:Body></s:Envelope>', 500);

  ({Future<void> received, Completer<void> reply}) holdNext(String action) {
    final received = Completer<void>();
    final reply = Completer<void>();
    beforeAction = (name) async {
      if (name == action) {
        beforeAction = null;
        received.complete();
        await reply.future;
      }
      return null;
    };
    return (received: received.future.timeout(const Duration(seconds: 2)), reply: reply);
  }

  late final client = MockClient((req) async {
    final action = req.headers['SOAPACTION']!.split('#').last.replaceAll('"', '');
    calls.add(action);
    final response = await beforeAction?.call(action);
    if (response != null) return response;
    final body = XmlDocument.parse(req.body);
    String arg(String n) =>
        body.descendantElements.firstWhere((e) => e.name.local == n).innerText;
    var out = '';
    switch (action) {
      case 'SetAVTransportURI':
        current = arg('CurrentURI');
        next = null;
        state = 'STOPPED';
      case 'SetNextAVTransportURI':
        next = arg('NextURI').isEmpty ? null : arg('NextURI');
      case 'Play':
        state = 'PLAYING';
      case 'Pause':
        state = 'PAUSED_PLAYBACK';
      case 'Stop':
        state = 'STOPPED';
      case 'GetTransportInfo':
        out = '<CurrentTransportState>$state</CurrentTransportState>';
      case 'GetPositionInfo':
        out = '<Track>1</Track><TrackDuration>$duration</TrackDuration>'
            '<RelTime>$position</RelTime><TrackURI>${current ?? ''}</TrackURI>';
    }
    return http.Response(
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
        '<u:${action}Response xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">$out'
        '</u:${action}Response></s:Body></s:Envelope>',
        200);
  });

  void finishTrack() {
    if (next != null) {
      current = next;
      next = null;
    } else {
      state = 'STOPPED';
    }
  }
}

QueueEntry entry(int n) {
  final uri = Uri.parse('http://server/track$n.flac');
  return QueueEntry(
    DidlItem(
        id: '$n', parentId: '0', title: 'Track $n', upnpClass: 'object.item.audioItem.musicTrack',
        artists: const [], creators: const [], album: null, genre: null, date: null,
        albumArt: null, rawXml: '<item id="$n"/>', resources: [DidlResource(uri: uri)],
        trackNumber: n),
    DidlResource(uri: uri),
  );
}

void main() {
  late FakeRenderer r;

  AvTransportQueue session({required bool setNext}) => AvTransportQueue(
        transport: AVTransport(
            SoapClient(r.client),
            UpnpService(
              serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
              serviceId: '',
              controlUrl: Uri.parse('http://renderer/avt'),
              eventSubUrl: Uri.parse('http://renderer/evt'),
              scpdUrl: Uri.parse('http://renderer/scpd'),
            )),
        sinks: const [],
        supportsSetNext: setNext,
        pollInterval: const Duration(milliseconds: 10),
      );

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));

  Future<RendererStatus> waitForNext(AvTransportQueue s, int track) {
    final uri = entry(track).resource.uri.toString();
    return s.status.firstWhere((_) => r.next == uri).timeout(const Duration(seconds: 2));
  }

  Future<RendererStatus> waitForPlaying(AvTransportQueue s, int index) =>
      s.status.firstWhere((event) => event.index == index && event.state == TransportState.playing)
          .timeout(const Duration(seconds: 2));

  setUp(() => r = FakeRenderer());

  test('gapless: queues the next track and follows the renderer onto it', () async {
    final s = session(setNext: true);
    await s.playQueue([entry(1), entry(2), entry(3)]);
    expect(r.current, 'http://server/track1.flac');
    expect(r.next, 'http://server/track2.flac');

    r.finishTrack();
    await settle();
    expect(s.index, 1);
    expect(r.next, 'http://server/track3.flac', reason: 'queues the one after');
    expect(r.calls.where((c) => c == 'SetAVTransportURI'), hasLength(1),
        reason: 'renderer moved on by itself; no restart');

    r.finishTrack();
    await settle();
    expect(s.index, 2);
    r.finishTrack(); // end of queue: renderer stops
    await settle();
    expect(s.current.state, TransportState.stopped);
    expect(r.calls.where((c) => c == 'SetAVTransportURI'), hasLength(1));
    await s.dispose();
  });

  test('retries a rejected SetNext on the new track and stops retrying after success', () async {
    final s = session(setNext: true);
    addTearDown(s.dispose);
    await s.playQueue([entry(1), entry(2), entry(3)]);
    var attempts = 0;
    r.beforeAction = (action) async {
      if (action == 'SetNextAVTransportURI' && ++attempts == 1) return FakeRenderer.transitionUnavailable();
      return null;
    };
    r.finishTrack();
    await waitForNext(s, 3);
    await settle();
    expect(attempts, 2);
    expect(r.current, 'http://server/track2.flac');
    r.finishTrack();
    await waitForPlaying(s, 2);
    expect(r.current, 'http://server/track3.flac');
    expect(r.calls.where((a) => a == 'SetAVTransportURI'), hasLength(1));
  });

  for (final firstPoll in [true, false]) {
    test('advances past a completed preloaded track (first PLAYING poll: $firstPoll)', () async {
      final s = session(setNext: true);
      addTearDown(s.dispose);
      await s.playQueue([entry(1), entry(2), entry(3)]);
      if (firstPoll) await waitForPlaying(s, 0);
      expect(r.next, 'http://server/track2.flac');
      r.calls.clear();
      r.finishTrack(); // The renderer starts B without the phone.
      r.finishTrack(); // The phone has not polled while B was playing.
      r.position = r.duration = '0:06:50';
      await waitForPlaying(s, 2);
      expect(r.current, 'http://server/track3.flac');
      expect(r.calls.where((a) => a == 'SetAVTransportURI'), hasLength(1), reason: 'B was never restarted');
    });
  }

  test('a stopped report from the old track does not skip the track that just started', () async {
    final s = session(setNext: true);
    addTearDown(s.dispose);
    await s.playQueue([entry(1), entry(2), entry(3)]);
    await waitForPlaying(s, 0);
    r.state = 'STOPPED';
    final position = r.holdNext('GetPositionInfo');
    await position.received; // GetTransportInfo already returned STOPPED for A.
    r.finishTrack();
    r.state = 'PLAYING';
    r.position = '0:00:00';
    position.reply.complete(); // GetPositionInfo now describes B.
    await waitForNext(s, 3);
    expect(s.index, 1);
    expect(r.current, 'http://server/track2.flac');
    expect(r.calls.where((a) => a == 'SetAVTransportURI'), hasLength(1), reason: 'only A needed starting');
  });

  test('a renderer that keeps rejecting SetNext is polled without sending SetNext every time', () async {
    final s = session(setNext: true);
    addTearDown(s.dispose);
    await s.playQueue([entry(1), entry(2), entry(3)]);
    var attempts = 0;
    r.beforeAction = (action) async {
      if (action != 'SetNextAVTransportURI') return null;
      attempts++;
      return FakeRenderer.transitionUnavailable();
    };
    r.finishTrack();
    await s.status.where((state) => state.index == 1).take(16).drain<void>().timeout(const Duration(seconds: 3));
    expect(attempts, inInclusiveRange(2, 8), reason: 'transient errors are retried with a delay');
    r.beforeAction = null;
    await waitForNext(s, 3);
  });

  test('an edit during SetNext leaves the new next track queued without overlapping requests', () async {
    final s = session(setNext: true);
    addTearDown(s.dispose);
    await s.playQueue([entry(1), entry(2), entry(3)]);
    r.calls.clear();
    final held = r.holdNext('SetNextAVTransportURI');
    r.finishTrack();
    await held.received;
    final edit = s.insert(2, [entry(9)]);
    try {
      await settle();
      expect(r.calls.where((a) => a == 'SetNextAVTransportURI'), hasLength(1));
    } finally {
      held.reply.complete();
    }
    await edit.timeout(const Duration(seconds: 2));
    await waitForNext(s, 9);
    expect(r.calls.where((a) => a == 'SetNextAVTransportURI'), hasLength(2));
  });

  test('without SetNext, starts the next track when the renderer stops', () async {
    final s = session(setNext: false);
    addTearDown(s.dispose);
    await s.playQueue([entry(1), entry(2)]);
    await settle(); // see PLAYING first
    final states = <TransportState>[];
    final subscription = s.status.listen((event) => states.add(event.state));
    addTearDown(subscription.cancel);
    final held = r.holdNext('Play');
    r.finishTrack();
    await held.received;
    try {
      expect(s.current.state, TransportState.transitioning, reason: 'the next track is starting');
    } finally {
      held.reply.complete();
    }
    await waitForPlaying(s, 1);
    expect(states, isNot(contains(TransportState.stopped)), reason: 'keep background audio active across the handover');
    expect(s.index, 1);
    expect(r.current, 'http://server/track2.flac');
    expect(r.state, 'PLAYING');
    expect(r.calls, isNot(contains('SetNextAVTransportURI')));
    r.finishTrack();
    await s.status.firstWhere((e) => e.state == TransportState.stopped).timeout(const Duration(seconds: 2));
    expect(s.index, 1, reason: 'the album ended');
  });

  for (final (description, failures, alreadyPlaying, expectedAttempts) in [
    ('retries Play once if the next track is stopped', 1, false, 2),
    ('leaves a track already playing after a lost Play response alone', 1, true, 1),
    ('stops retrying after the second failed Play', 2, false, 2),
  ]) {
    test(description, () async {
      final s = session(setNext: false);
      addTearDown(s.dispose);
      await s.playQueue([entry(1), entry(2), entry(3)]);
      await settle();
      var attempts = 0;
      r.beforeAction = (action) async {
        if (action != 'Play' || ++attempts > failures) return null;
        if (alreadyPlaying) {
          r.state = 'PLAYING';
          throw http.ClientException('Play response interrupted');
        }
        return FakeRenderer.transitionUnavailable();
      };
      r.finishTrack();
      final expectedState = failures == 2 ? TransportState.stopped : TransportState.playing;
      await s.status.firstWhere((event) => attempts >= expectedAttempts && event.state == expectedState)
          .timeout(const Duration(seconds: 2));
      await settle();
      expect(attempts, expectedAttempts);
      expect(r.current, 'http://server/track2.flac');
    });
  }

  test('user pause and stop are published without advancing', () async {
    final s = session(setNext: false);
    await s.playQueue([entry(1), entry(2)]);
    await settle();
    await s.pause();
    await settle();
    expect(s.current.state, TransportState.paused);
    expect(s.index, 0);
    await s.play();
    await settle();
    expect(s.current.state, TransportState.playing);
    await s.stop();
    await settle();
    expect(s.current.state, TransportState.stopped);
    expect(s.index, 0);
    expect(r.current, 'http://server/track1.flac');
    await s.dispose();
  });

  test('detects another control point taking over', () async {
    final s = session(setNext: true);
    await s.playQueue([entry(1)]);
    r.current = 'http://elsewhere/other.mp3';
    await settle();
    expect(s.current.detached, isTrue);
    await s.dispose();
  });

  test('editing the queue re-sends the next track only when it changed', () async {
    final s = session(setNext: true);
    await s.playQueue([entry(1), entry(2), entry(3)]);
    expect(r.next, 'http://server/track2.flac');

    await s.insert(1, [entry(9)]); // play next
    expect(r.next, 'http://server/track9.flac');
    final sets = r.calls.where((c) => c == 'SetNextAVTransportURI').length;
    await s.insert(s.queue.length, [entry(7)]); // add to end
    expect(r.calls.where((c) => c == 'SetNextAVTransportURI'), hasLength(sets));

    await s.removeAt(1); // remove the upcoming track
    expect(r.next, 'http://server/track2.flac');
    await s.move(3, 1); // move track 7 up next
    expect(r.next, 'http://server/track7.flac');
    expect(s.queue.map((e) => e.item.id), ['1', '7', '2', '3']);
    await s.dispose();
  });

  test('repeat all queues the first track after the last', () async {
    final s = session(setNext: true);
    await s.playQueue([entry(1), entry(2)], startIndex: 1);
    expect(r.next, isNull);
    await s.setRepeat(QueueRepeat.all);
    expect(r.next, 'http://server/track1.flac');
    r.finishTrack();
    await settle();
    expect(s.index, 0);
    expect(r.next, 'http://server/track2.flac');
    await s.setRepeat(QueueRepeat.off);
    await s.dispose();
  });

  test('repeat all without SetNext starts again from the top', () async {
    final s = session(setNext: false);
    await s.playQueue([entry(1), entry(2)], startIndex: 1);
    await s.setRepeat(QueueRepeat.all);
    await settle();
    r.finishTrack();
    await settle();
    expect(s.index, 0);
    expect(r.current, 'http://server/track1.flac');
    expect(r.state, 'PLAYING');
    await s.dispose();
  });

  test('repeat one plays the track again and takes back the next', () async {
    final s = session(setNext: true);
    await s.playQueue([entry(1), entry(2)]);
    expect(r.next, 'http://server/track2.flac');
    await s.setRepeat(QueueRepeat.one);
    expect(r.next, isNull);
    await settle();
    r.finishTrack();
    await settle();
    expect(s.index, 0);
    expect(r.current, 'http://server/track1.flac');
    expect(r.state, 'PLAYING');
    await s.skipTo(1);
    expect(s.index, 1, reason: 'skipping still moves on');
    await s.dispose();
  });

  test('removing the last track after the current one takes it back from the renderer', () async {
    final s = session(setNext: true);
    await s.playQueue([entry(1), entry(2)]);
    await s.removeAt(1);
    expect(r.next, isNull);
    await s.dispose();
  });

  test('reorder sends the new next track', () async {
    final s = session(setNext: true);
    final e = [entry(1), entry(2), entry(3)];
    await s.playQueue(e);
    await s.reorder([e[0], e[2], e[1]], 0);
    expect(r.next, 'http://server/track3.flac');
    expect(r.calls.where((c) => c == 'SetAVTransportURI'), hasLength(1));
    await s.dispose();
  });

  test('removing the playing track starts the next one', () async {
    final s = session(setNext: true);
    await s.playQueue([entry(1), entry(2), entry(3)]);
    await s.removeAt(0);
    expect(r.current, 'http://server/track2.flac');
    expect(s.index, 0);
    await s.dispose();
  });

  test('after an app restart, follows a saved queue containing the current track', () async {
    final saved = [entry(1), entry(2), entry(3)];
    final first = session(setNext: true);
    await first.playQueue(saved);
    r.finishTrack(); // now on track 2, with nothing queued after it
    await first.dispose();

    final again = session(setNext: true);
    expect(await again.attach(saved), isTrue);
    expect(again.index, 1);
    expect(r.next, 'http://server/track3.flac', reason: 'next track handed over again');
    expect(r.calls.where((c) => c == 'SetAVTransportURI'), hasLength(1), reason: 'not restarted');
    await again.dispose();
  });

  for (final setNext in [true, false]) {
    test('a matching AVTransport queue continues through network loss with SetNext=$setNext', () async {
      final saved = [entry(1), entry(2)];
      r.current = saved.first.resource.uri.toString();
      r.state = 'PLAYING';
      final s = session(setNext: setNext);
      addTearDown(s.dispose);
      expect(await s.attach(saved), isTrue);
      final lost = s.status.firstWhere((status) => status.connectionLost);
      r.beforeAction = (_) async => http.Response('', 504);
      expect((await lost).index, 0);
      final recovered = s.status.firstWhere((status) => !status.connectionLost);
      r.beforeAction = null;
      expect((await recovered).state, TransportState.playing);
      expect(r.calls, isNot(contains('Play')));
      expect(r.next, setNext ? saved.last.resource.uri.toString() : null);
      r.finishTrack();
      await waitForPlaying(s, 1);
      expect(r.current, saved.last.resource.uri.toString());
      expect(r.calls.where((c) => c == 'Play'), hasLength(setNext ? 0 : 1));
    });
  }

  test('a stopped AVTransport track in the saved queue stays read-only', () async {
    final saved = [entry(1), entry(2)];
    r.current = saved.first.resource.uri.toString();
    r.state = 'STOPPED';
    final s = session(setNext: true);
    addTearDown(s.dispose);
    expect(await s.attach(saved), isTrue);
    await settle();
    expect(s.current.state, TransportState.stopped);
    expect(r.calls, everyElement(isIn(['GetTransportInfo', 'GetPositionInfo'])));
  });

  test('does not take over a renderer playing something else', () async {
    r.current = 'http://elsewhere/other.mp3';
    r.state = 'PLAYING';
    final s = session(setNext: true);
    expect(await s.attach([entry(1)]), isFalse);
    expect(r.calls, isNot(contains('SetNextAVTransportURI')));
    await s.dispose();
  });
}
