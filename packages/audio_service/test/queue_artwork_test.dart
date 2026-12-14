import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:audio_service_platform_interface/no_op_audio_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _Session extends NoOpAudioService {
  List<MediaItemMessage> queue = [];
  final updates = <MediaItemMessage>[];

  @override
  Future<void> setQueue(SetQueueRequest request) async => queue = request.queue;

  @override
  Future<void> setMediaItem(SetMediaItemRequest request) async => updates.add(request.mediaItem);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the native queue uses content URIs while Now Playing waits for the current cover only', () async {
    final previous = AudioServicePlatform.instance;
    final session = _Session();
    AudioServicePlatform.instance = session;
    addTearDown(() => AudioServicePlatform.instance = previous);
    final first = MediaItem(id: '1', title: 'First', artUri: Uri.parse('https://example.org/1'));
    final next = MediaItem(id: '2', title: 'Next', artUri: Uri.parse('https://example.org/2'));
    final delayed = Completer<String?>();
    final handler = await AudioService.init(
      builder: BaseAudioHandler.new,
      queueArtwork: (uri) => uri?.replace(scheme: 'content', host: 'player'),
      artworkFile: (uri) async => uri == first.artUri ? await delayed.future : '/cache/2.art',
    );
    handler.queue.add([first, next]);
    handler.mediaItem.add(first);
    await pumpEventQueue();
    expect(session.queue.map((item) => item.artUri.toString()), ['content://player/1', 'content://player/2']);
    expect(handler.queue.value.first.artUri, first.artUri);
    expect(session.updates.single.artUri, isNull);
    handler.mediaItem.add(next);
    await pumpEventQueue();
    delayed.complete('/cache/1.art');
    await pumpEventQueue();
    expect(session.updates.map((item) => item.id), ['1', '2', '2']);
    expect(session.updates.last.extras?['artCacheFile'], '/cache/2.art');
    expect(handler.mediaItem.value?.artUri, next.artUri);
  });
}
