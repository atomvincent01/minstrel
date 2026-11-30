import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A device preference that stays off until the listener enables it.
class BoolPreference extends ValueNotifier<bool> {
  final SharedPreferences _prefs;
  final String _key;

  BoolPreference(this._prefs, this._key) : super(_prefs.getBool(_key) ?? false);

  Future<void> setEnabled(bool enabled) async {
    if (!await _prefs.setBool(_key, enabled)) {
      throw Exception('Could not save $_key');
    }
    if (_prefs.getBool(_key) == enabled) value = enabled;
  }
}

class PreferenceSwitch extends StatelessWidget {
  final BoolPreference preference;
  final String title;
  final String subtitle;

  const PreferenceSwitch({
    super.key,
    required this.preference,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: preference,
        builder: (context, enabled, _) => SwitchListTile(
          title: Text(title),
          subtitle: Text(subtitle),
          value: enabled,
          onChanged: (value) async {
            try {
              await preference.setEnabled(value);
            } on Exception {
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Couldn\'t save this setting.')));
              }
            }
          },
        ),
      );
}
