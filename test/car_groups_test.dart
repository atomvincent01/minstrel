import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/car/car_groups.dart';

void main() {
  /// Every title in exactly one group, each group within the size.
  void expectPartition(List<CarGroup> groups, int count, {int size = carGroupSize}) {
    final all = [for (final g in groups) ...g.members]..sort();
    expect(all, List.generate(count, (i) => i));
    for (final g in groups) {
      expect(g.members.length, lessThanOrEqualTo(size), reason: g.label);
      expect(g.members, [...g.members]..sort(), reason: 'keeps the original order');
    }
  }

  test('merges neighbouring letters into the fewest groups', () {
    final titles = [
      for (final letter in 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'.split(''))
        for (var i = 0; i < 20; i++) '$letter${String.fromCharCode(97 + i)} artist',
      for (var i = 0; i < 10; i++) '${i}0 Band',
      '"Quoted"',
    ];
    final groups = carGroups(titles);
    expectPartition(groups, titles.length);
    expect(groups.map((g) => g.label), ['#–D', 'E–I', 'J–N', 'O–R', 'S–W', 'X–Z']);
    expect(groups.first.members.length, 10 + 80);
  });

  test('splits a letter with too many titles by the letters that follow', () {
    final titles = [
      for (var i = 0; i < 26; i++)
        for (var j = 0; j < 6; j++) 'M${String.fromCharCode(97 + i)}$j',
      'Zed',
      'Abba',
    ];
    final groups = carGroups(titles);
    expectPartition(groups, titles.length);
    expect(groups.map((g) => g.label), ['A–Mp', 'Mq–Z']);
  });

  test('cuts titles that begin exactly alike into numbered runs', () {
    final titles = [for (var i = 0; i < 250; i++) 'Bach', 'Beethoven'];
    final groups = carGroups(titles);
    expectPartition(groups, titles.length);
    expect(groups.map((g) => g.label), ['Bach 1', 'Bach 2', 'Bach 3–Be']);
  });

  test('never merges across alphabets', () {
    final titles = [
      for (var i = 0; i < 30; i++) 'Tango $i',
      for (var i = 0; i < 5; i++) 'Zappa $i',
      for (final name in ['Агата', 'Бах', 'Сплин', 'Яблоко']) name,
      'Ωmega',
    ];
    final groups = carGroups(titles);
    expectPartition(groups, titles.length);
    expect(groups.map((g) => g.label), ['T–Z', 'Ω', 'А–Я']);
    expect(groups.map((g) => g.script), [null, 'Greek', 'Cyrillic']);
  });

  test('a smaller size gives finer groups', () {
    final titles = [for (var i = 0; i < 40; i++) 'S${String.fromCharCode(97 + i % 26)}${i ~/ 26}'];
    final groups = carGroups(titles, size: 10);
    expectPartition(groups, titles.length, size: 10);
    expect(groups.length, 4);
  });
}
