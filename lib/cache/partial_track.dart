import 'dart:io';

/// A contiguous prefix, kept separate from playable offline entries.
/// The file length is authoritative even if the app exited during a write.
class PartialTrack {
  File file;
  int bytes = 0;
  int? length;
  String? tag;
  String? profile;
  String? mimeType;
  void Function()? cancelWriter;

  PartialTrack(this.file);

  Map<String, Object?> toJson() => {
    'file': file.uri.pathSegments.last,
    if (length != null) 'length': length,
    if (tag != null) 'tag': tag,
    if (profile != null) 'profile': profile,
    if (mimeType != null) 'mime': mimeType,
  };

  static Future<PartialTrack?> restore(Directory dir, Object? row) async {
    if (row is! Map || row['file'] is! String) return null;
    final name = row['file'] as String;
    if (!RegExp(r'^partial-[0-9]+$').hasMatch(name)) return null;
    final file = File('${dir.path}/$name');
    if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file) return null;
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size <= 0) return null;
    final length = row['length'];
    if (length != null && (length is! int || length < stat.size)) return null;
    return PartialTrack(file)
      ..bytes = stat.size
      ..length = length as int?
      ..tag = row['tag'] as String?
      ..profile = row['profile'] as String?
      ..mimeType = row['mime'] as String?;
  }
}
