import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/boolean_preference.dart';
import 'package:minstrel/pages/browse_page.dart';
import 'package:minstrel/pages/settings_page.dart';
import 'package:minstrel/widgets/cover_art.dart';
import 'package:minstrel/widgets/track_info.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('formatDuration', () {
    expect(formatDuration(const Duration(minutes: 4, seconds: 5)), '4:05');
    expect(formatDuration(const Duration(hours: 1, minutes: 2, seconds: 3)), '1:02:03');
    expect(formatDuration(null), '');
  });

  test('filter text ignores case and accents', () {
    expect(foldForSearch('Dvořák'), 'dvorak');
    expect(foldForSearch('BEYONCÉ'), 'beyonce');
    expect(foldForSearch('Straße Œuvre'), 'strasse oeuvre');
  });

  testWidgets('settings show the version and build', (tester) async {
    PackageInfo.setMockInitialValues(
        appName: 'Minstrel', packageName: 'p', version: '1.0.1', buildNumber: '11', buildSignature: '');
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AppVersion())));
    await tester.pump();
    expect(find.text('Minstrel 1.0.1 (build 11)'), findsOneWidget);
  });

  Future<void> tapSetting(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  testWidgets('track number, duration and menu line up with the first line of a wrapped title', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'showTrackDetails': true});
    final details = TrackDetailsPreference(await SharedPreferences.getInstance());
    addTearDown(details.dispose);
    const long = 'Phantasien, Op. 116: II. Intermezzo in A minor, Andante — a title long enough to wrap';
    final items = [
      for (final (index, title) in [long, 'Short'].indexed)
        '<item id="$index" parentID="0"><dc:title>$title</dc:title>'
            '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
            '<upnp:originalTrackNumber>${index + 7}</upnp:originalTrackNumber>'
            '<upnp:artist>Soloist</upnp:artist>'
            '<res duration="0:04:05" protocolInfo="http-get:*:audio/flac:*">http://h/$index.flac</res></item>',
    ];
    final tracks = parseDidlLite(wrapDidlLite(items.join())).whereType<DidlItem>().toList();
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.iOS),
      home: Scaffold(body: Column(children: [
        for (final track in tracks)
          ItemTile(item: track, trackDetails: details, onTap: () {}, onMore: () {}),
      ])),
    ));

    for (final (index, title) in [long, 'Short'].indexed) {
      final row = find.widgetWithText(ItemTile, title);
      final text = find.text(title);
      final lines = (tester.getSize(text).height / tester.getSize(find.text('Short')).height).round();
      expect(lines, index == 0 ? 2 : 1, reason: 'the long title should wrap');
      final firstLine = tester.getTopLeft(text).dy + tester.getSize(find.text('Short')).height / 2;
      double centre(Finder f) => tester.getCenter(find.descendant(of: row, matching: f)).dy;
      expect(centre(find.text('${index + 7}')), closeTo(firstLine, 2), reason: 'number');
      expect(centre(find.text('4:05')), closeTo(firstLine, 2), reason: 'duration');
      expect(centre(find.byTooltip('More')), closeTo(firstLine, 2), reason: 'menu');
    }
  });

  testWidgets('track rows show only the selected, available details on a phone', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final details = TrackDetailsPreference(await SharedPreferences.getInstance());
    addTearDown(details.dispose);
    const composer = '<upnp:artist role="Composer">Berg</upnp:artist>';
    const tags = [
      '<upnp:artist>Soloist</upnp:artist><upnp:album>Recital</upnp:album>$composer',
      '<dc:creator>Soloist</dc:creator>',
      '<upnp:album>Recital</upnp:album>',
      composer,
      '',
    ];
    final items = [
      for (final (index, credits) in tags.indexed)
        '<item id="$index" parentID="0"><dc:title>Track $index</dc:title>'
            '<upnp:class>object.item.audioItem.musicTrack</upnp:class>$credits</item>',
    ];
    final tracks = parseDidlLite(wrapDidlLite(items.join())).whereType<DidlItem>();

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.iOS),
      home: Scaffold(body: Column(children: [
        TrackDetailsSettings(preference: details),
        for (final track in tracks)
          ItemTile(item: track, trackDetails: details, onTap: () {}, onMore: () {}),
      ])),
    ));
    final rows = find.descendant(of: find.byType(ItemTile), matching: find.byType(ListTile));
    Iterable<String?> subtitles() =>
        tester.widgetList<ListTile>(rows).map((row) => ((row.subtitle as Padding?)?.child as Text?)?.data);

    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
    expect(subtitles(), List.filled(tags.length, null));
    final compactHeight = tester.getSize(rows.first).height;

    await tapSetting(tester, 'Tracks');
    expect(subtitles(), ['Soloist · Recital', 'Soloist', 'Recital', null, null]);
    await tapSetting(tester, 'Composer');
    expect(subtitles(), ['Soloist · Recital · Berg', 'Soloist', 'Recital', 'Berg', null]);
    final subtitle = tester.widget<Text>(find.text('Soloist · Recital · Berg'));
    expect(subtitle.maxLines, 1);
    expect(subtitle.overflow, TextOverflow.ellipsis);
    expect(tester.getSize(rows.last).height, compactHeight);

    await tapSetting(tester, 'Artist');
    expect(subtitles(), ['Recital · Berg', null, 'Recital', 'Berg', null]);
    await tapSetting(tester, 'Album');
    expect(subtitles(), ['Berg', null, null, 'Berg', null]);
    await tapSetting(tester, 'Tracks');
    expect(subtitles(), List.filled(tags.length, null));
    await tapSetting(tester, 'Tracks');
    await tapSetting(tester, 'Composer');
    expect(subtitles(), List.filled(tags.length, null));
    expect(tester.getSize(rows.first).height, compactHeight);
  });

  testWidgets('second line switches are independent and preserve existing track field choices', (tester) async {
    SharedPreferences.setMockInitialValues({'showTrackDetails': true});
    final prefs = await SharedPreferences.getInstance();
    Future<void> openSettings() async {
      final details = TrackDetailsPreference(prefs);
      addTearDown(details.dispose);
      final albums = BoolPreference(prefs, 'showAlbumDetails', defaultValue: true);
      addTearDown(albums.dispose);
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: SecondLineSettings(albums: albums, tracks: details))));
    }

    Iterable<bool?> checks() => tester.widgetList<Checkbox>(find.byType(Checkbox)).map((box) => box.value);

    bool enabled(String label) => tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, label)).value;

    await openSettings();
    expect(find.text('Second line in lists'), findsOneWidget);
    expect(enabled('Albums'), isTrue);
    expect(enabled('Tracks'), isTrue);
    await tapSetting(tester, 'Albums');
    expect(enabled('Tracks'), isTrue);
    expect(checks(), [true, true, false]);
    await tapSetting(tester, 'Artist');
    await tapSetting(tester, 'Album');
    await tapSetting(tester, 'Composer');
    await tapSetting(tester, 'Tracks');
    await prefs.reload();
    await openSettings();
    expect(enabled('Albums'), isFalse);
    expect(enabled('Tracks'), isFalse);
    expect(checks(), isEmpty);
    await tapSetting(tester, 'Tracks');
    expect(enabled('Albums'), isFalse);
    expect(checks(), [false, false, true]);
  });

  test('track info lists the tags and the format', () {
    const xml = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
        '<item id="1" parentID="0"><dc:title>Sonata</dc:title><upnp:artist>Shura Cherkassky</upnp:artist>'
        '<upnp:artist role="Composer">Alban Berg</upnp:artist><upnp:album>Recital</upnp:album>'
        '<upnp:genre>Classical</upnp:genre><upnp:genre>Piano</upnp:genre>'
        '<upnp:originalTrackNumber>6</upnp:originalTrackNumber><upnp:albumArtist>Cherkassky</upnp:albumArtist>'
        '<res duration="0:10:23" size="36223490" bitsPerSample="16" sampleFrequency="44100" nrAudioChannels="2" '
        'protocolInfo="http-get:*:audio/flac:*">http://s/6.flac</res>'
        '<res protocolInfo="http-get:*:audio/mpeg:*" bitrate="40000">http://s/6.mp3</res>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class></item></DIDL-Lite>';
    final item = parseDidlLite(xml).single as DidlItem;
    final rows = trackInfoRows(item);
    expect(Map.fromEntries(rows.map((r) => MapEntry(r.$1, r.$2))), {
      'Artist': 'Shura Cherkassky',
      'Composer': 'Alban Berg',
      'Album': 'Recital',
      'Track': '6',
      'Genre': 'Classical, Piano',
      'Duration': '10:23',
      'Format': 'FLAC 16/44.1',
      'Type': 'audio/flac',
      'Sample rate': '44100 Hz',
      'Bit depth': '16 bit',
      'Channels': '2',
      'Size': '34.5 MB',
      'URL': 'http://s/6.flac',
      'Also as': 'MP3 320k',
      'Album artist': 'Cherkassky',
    });
    final labels = rows.map((r) => r.$1).toList();
    expect(labels.where((label) => label == 'Genre'), hasLength(1));
    // The other format sits just under Format: behind an upsampled stream
    // it's the original file, and people look for it there.
    expect(labels.indexOf('Also as'), labels.indexOf('Format') + 1);
  });
}
