import 'dart:collection';

import 'package:minstrel_core/minstrel_core.dart';

import '../widgets/fast_scroll.dart';

/// CarPlay shows a folder list longer than this as groups by letter. The
/// car's own limit is unknown (some cut lists at 500); 100 stays well clear
/// of it and is still quick to scroll.
const carGroupSize = 100;

typedef CarGroup = ({String label, List<int> members});

/// The fewest runs of neighbouring letters, A–C or S, with at most [size]
/// titles each. A letter with more is split by the letters that follow
/// (Ma–Me, Mi–My), and titles that begin exactly alike are cut into
/// numbered runs. Each group lists its members' indexes in [titles], in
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
  void close() {
    if (run.isEmpty) return;
    final label = run.length == 1 ? run.first.label : '${run.first.label}–${run.last.label}';
    groups.add((label: label, members: [for (final unit in run) ...unit.members]..sort()));
    run = [];
    count = 0;
  }

  for (final unit in units) {
    if (count + unit.members.length > size) close();
    run.add(unit);
    count += unit.members.length;
  }
  close();
  return groups;
}

void _split(List<int> members, List<String> keys, int depth, String label, int size, List<CarGroup> out) {
  if (members.length <= size) {
    out.add((label: label, members: members));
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
      out.add((label: '$label $n', members: members.sublist(start, (start + size).clamp(0, members.length))));
    }
    return;
  }
  for (final MapEntry(key: next, value: bucket) in buckets.entries) {
    final sub = next.isEmpty ? label : _label(keys[bucket.first].substring(0, depth + 1));
    _split(bucket, keys, depth + 1, sub, size, out);
  }
}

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
