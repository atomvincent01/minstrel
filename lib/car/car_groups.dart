import 'dart:collection';

import 'package:minstrel_core/minstrel_core.dart';

import '../widgets/fast_scroll.dart';

/// CarPlay shows a folder list longer than this as groups by letter. The
/// car's own limit is unknown (some cut lists at 500); 100 stays well clear
/// of it and is still quick to scroll.
const carGroupSize = 100;

/// [script] names the alphabet of a non-Latin group, such as Cyrillic,
/// whose letters (А–С) can look Latin.
typedef CarGroup = ({String label, List<int> members, String? script});

/// The fewest runs of neighbouring letters, A–C or S, with at most [size]
/// titles each. A run never crosses from one alphabet into another, so
/// Cyrillic titles get their own groups (А–Я) after Z rather than T–Я.
/// A letter with more is split by the letters that follow (Ma–Me, Mi–My),
/// and titles that begin exactly alike are cut into numbered runs. Each group lists its members' indexes in [titles], in
/// their original order.
List<CarGroup> carGroups(List<String> titles, {int size = carGroupSize}) {
  final keys = [for (final title in titles) _key(title)];
  final byLetter = <String, List<int>>{};
  for (var i = 0; i < titles.length; i++) {
    (byLetter[fastScrollLetter(titles[i])] ??= []).add(i);
  }
  final letters = byLetter.keys.toList()
    ..sort((a, b) => a == b ? 0 : a == '#' ? -1 : b == '#' ? 1 : a.compareTo(b));
  final units = <CarGroup>[];
  for (final letter in letters) {
    _split(byLetter[letter]!, keys, 1, letter, size, units);
  }

  final groups = <CarGroup>[];
  var run = <CarGroup>[];
  var count = 0;
  var script = -1;
  void close() {
    if (run.isEmpty) return;
    final label = run.length == 1 ? run.first.label : '${run.first.label}–${run.last.label}';
    groups.add((
      label: label,
      members: [for (final unit in run) ...unit.members]..sort(),
      script: _scriptNames[script],
    ));
    run = [];
    count = 0;
  }

  for (final unit in units) {
    final unitScript = _script(unit.label);
    if (count + unit.members.length > size || unitScript != script) close();
    script = unitScript;
    run.add(unit);
    count += unit.members.length;
  }
  close();
  return groups;
}

void _split(List<int> members, List<String> keys, int depth, String label, int size, List<CarGroup> out) {
  if (members.length <= size) {
    out.add((label: label, members: members, script: null));
    return;
  }
  final buckets = SplayTreeMap<String, List<int>>();
  for (final i in members) {
    final key = keys[i];
    (buckets[depth < key.length ? key[depth] : ''] ??= []).add(i);
  }
  if (buckets.length == 1 && buckets.containsKey('')) {
    // The same title many times over: nothing left to split by.
    for (var start = 0, n = 1; start < members.length; start += size, n++) {
      final end = (start + size).clamp(0, members.length);
      out.add((label: '$label $n', members: members.sublist(start, end), script: null));
    }
    return;
  }
  for (final MapEntry(key: next, value: bucket) in buckets.entries) {
    final sub = next.isEmpty ? label : _label(keys[bucket.first].substring(0, depth + 1));
    _split(bucket, keys, depth + 1, sub, size, out);
  }
}

/// Which alphabet a group label starts in: 0 for Latin, digits and
/// symbols, otherwise a number per script.
int _script(String label) {
  final c = label.isEmpty ? '#' : label[0].toUpperCase();
  if (c.toLowerCase() == c || RegExp('[A-Z]').hasMatch(c)) return 0;
  final code = c.runes.first;
  for (final (i, (start, end)) in _scriptRanges.indexed) {
    if (code >= start && code <= end) return i + 1;
  }
  return 0x10000 + (code >> 8);
}

const _scriptRanges = [(0x370, 0x3ff), (0x400, 0x52f), (0x530, 0x58f), (0x590, 0x5ff), (0x600, 0x6ff)];
const _scriptNames = {1: 'Greek', 2: 'Cyrillic', 3: 'Armenian', 4: 'Hebrew', 5: 'Arabic'};

/// The folded title from its first letter or digit, as [fastScrollLetter]
/// reads it.
String _key(String title) {
  final folded = foldForSearch(title.trim());
  var start = 0;
  while (start < folded.length && (folded[start].trim().isEmpty || '"\'([{¿¡.'.contains(folded[start]))) {
    start++;
  }
  return folded.substring(start);
}

String _label(String prefix) {
  final trimmed = prefix.trimRight();
  return trimmed.isEmpty ? '#' : trimmed[0].toUpperCase() + trimmed.substring(1);
}
