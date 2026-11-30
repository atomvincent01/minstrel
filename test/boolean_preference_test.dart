import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/boolean_preference.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('optional switches start off and save only their own choice', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final first = BoolPreference(prefs, 'first');
    final second = BoolPreference(prefs, 'second');
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Column(children: [
      PreferenceSwitch(preference: first, title: 'First', subtitle: 'First choice'),
      PreferenceSwitch(preference: second, title: 'Second', subtitle: 'Second choice'),
    ]))));
    Iterable<bool> switches() =>
        tester.widgetList<SwitchListTile>(find.byType(SwitchListTile)).map((tile) => tile.value);

    expect(switches(), [false, false]);
    await tester.tap(find.text('Second'));
    await tester.pumpAndSettle();
    expect(switches(), [false, true]);
    await prefs.reload();
    final restored = BoolPreference(prefs, 'second');
    addTearDown(restored.dispose);
    expect(restored.value, isTrue);
    await tester.tap(find.text('Second'));
    await tester.pumpAndSettle();
    expect(switches(), [false, false]);
    expect(prefs.getBool('second'), isFalse);
    expect(prefs.containsKey('first'), isFalse);
  });
}
