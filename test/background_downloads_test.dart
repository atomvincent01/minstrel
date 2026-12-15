import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/cache/background_downloads.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.minstrelplayer/backgroundDownloads');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late BackgroundDownloads downloads;
  late List<bool> requests;
  late List<bool> changes;
  Future<bool> Function(bool)? respond;

  setUp(() {
    requests = [];
    changes = [];
    respond = null;
    messenger.setMockMethodCallHandler(channel, (call) {
      // Timer-driven requests may arrive during tester.pump().
      if (call.method != 'setActive') throw StateError('Unexpected method: ${call.method}');
      final start = call.arguments as bool;
      requests.add(start);
      return respond?.call(start) ?? Future.value(start);
    });
    downloads = BackgroundDownloads();
    downloads.addListener(() => changes.add(downloads.value));
  });

  tearDown(() {
    downloads.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> expire() async {
    final message = channel.codec.encodeMethodCall(const MethodCall('expired'));
    await messenger.handlePlatformMessage(channel.name, message, null);
  }

  testWidgets('only opted-in work holds one grant, released on idle or switch off', (tester) async {
    downloads.update(enabled: false, hasWork: true);
    downloads.update(enabled: true, hasWork: false);
    await tester.pump();
    expect(requests, isEmpty);
    expect(downloads.value, isFalse);

    downloads.update(enabled: true, hasWork: true);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(downloads.value, isTrue);
    downloads.resumed();
    downloads.update(enabled: true, hasWork: false);
    await tester.pump(const Duration(milliseconds: 100));
    downloads.update(enabled: true, hasWork: true);
    await tester.pump(const Duration(seconds: 1));
    expect(requests, [true]);
    downloads.update(enabled: true, hasWork: false);
    await tester.pump(const Duration(seconds: 1));
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    downloads.update(enabled: false, hasWork: true);
    await tester.pump();
    expect(requests, [true, false, true, false]);
    expect(changes, requests);
  });

  testWidgets('expiry blocks further tracks until the phone resumes', (tester) async {
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    await expire();
    expect(downloads.value, isFalse);
    downloads.update(enabled: true, hasWork: false);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(requests, [true]);
    downloads.resumed();
    await tester.pump();
    expect(requests, [true, true]);
    expect(changes, [true, false, true]);
  });

  testWidgets('denial or an unavailable channel waits for resume or an explicit toggle', (tester) async {
    respond = (_) async => false;
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    downloads.update(enabled: true, hasWork: false);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(requests, [true]);

    respond = (_) async => throw MissingPluginException();
    downloads.resumed();
    await tester.pump();
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(requests, [true, true]);
    expect(changes, isEmpty);

    respond = null;
    downloads.update(enabled: false, hasWork: true);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(changes, [true]);
  });

  testWidgets('idle during start releases the late grant before starting again', (tester) async {
    final start = Completer<bool>();
    final stop = Completer<bool>();
    respond = (active) => active ? start.future : stop.future;
    downloads.update(enabled: true, hasWork: true);
    downloads.update(enabled: true, hasWork: false);
    await tester.pump();
    expect(requests, [true]);
    start.complete(true);
    await tester.pump();
    expect(changes, isEmpty);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    expect(requests, [true, false]);
    stop.complete(false);
    await tester.pump();
    expect(requests, [true, false, true]);
    expect(changes, [true]);
  });

  testWidgets('expiry wins over a late grant', (tester) async {
    final start = Completer<bool>();
    respond = (_) => start.future;
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    await expire();
    start.complete(true);
    await tester.pump();
    expect(requests, [true]);
    expect(changes, isEmpty);
  });

  testWidgets('resume during a denied start retries once and disposal releases it', (tester) async {
    final start = Completer<bool>();
    respond = (_) => start.future;
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    downloads.resumed();
    respond = null;
    start.complete(false);
    await tester.pump();
    expect(requests, [true, true]);
    expect(downloads.value, isTrue);
    downloads.dispose();
    await tester.pump();
    expect(requests, [true, true, false]);
    expect(changes, [true]);
  });

  testWidgets('disposing during start releases the grant without notifying', (tester) async {
    final start = Completer<bool>();
    respond = (active) => active ? start.future : Future.value(false);
    downloads.update(enabled: true, hasWork: true);
    await tester.pump();
    downloads.dispose();
    start.complete(true);
    await tester.pump();
    expect(requests, [true, false]);
    expect(changes, isEmpty);
  });
}
