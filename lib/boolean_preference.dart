import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A device preference that notifies open pages after a change is saved.
class SavedPreference<T> extends ValueNotifier<T> {
  final String _key;
  final T Function() _read;
  final Future<bool> Function(T) _write;

  SavedPreference(this._key, this._read, this._write) : super(_read());

  Future<void> setValue(T choice) async {
    if (!await _write(choice)) {
      throw Exception('Could not save $_key');
    }
    if (_read() == choice) value = choice;
  }

  Future<void> saveFrom(BuildContext context, T choice) async {
    try {
      await setValue(choice);
    } on Exception {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("Couldn't save this setting.")));
      }
    }
  }
}

class BoolPreference extends SavedPreference<bool> {
  BoolPreference(SharedPreferences prefs, String key, {bool defaultValue = false})
      : super(key, () => prefs.getBool(key) ?? defaultValue, (enabled) => prefs.setBool(key, enabled));

  Future<void> setEnabled(bool enabled) => setValue(enabled);
}

class TrackDetailsPreference {
  final BoolPreference enabled;
  final Map<TrackDetailField, BoolPreference> fields;
  late final changes = Listenable.merge([enabled, ...fields.values]);

  TrackDetailsPreference(SharedPreferences prefs)
      : enabled = BoolPreference(prefs, 'showTrackDetails'),
        fields = {
          for (final field in TrackDetailField.values)
            field: BoolPreference(prefs, 'trackDetail.${field.name}',
                defaultValue: TrackDetailField.defaults.contains(field)),
        };

  Iterable<TrackDetailField> get selected => [
        for (final entry in fields.entries)
          if (entry.value.value) entry.key,
      ];

  void dispose() {
    enabled.dispose();
    for (final preference in fields.values) {
      preference.dispose();
    }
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
          onChanged: (value) => preference.saveFrom(context, value),
        ),
      );
}
