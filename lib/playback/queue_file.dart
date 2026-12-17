import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';

/// The last playback checkpoint. A pause, car disconnect and suspension
/// can arrive together. Replace the previous file only after a complete write.
class QueueFile {
  QueueFile(Directory directory) : _file = File('${directory.path}/queue.json');

  final File _file;
  Future<void> _saving = Future.value();

  Future<QueueSnapshot?> read() async {
    await _saving;
    try {
      return await _file.exists() ? QueueSnapshot.decode(await _file.readAsString()) : null;
    } on FileSystemException catch (error) {
      debugPrint('Could not read the playback queue: $error');
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<void> save(QueueSnapshot snapshot, {required bool includeServerUdn}) {
    final data = snapshot.encode(includeServerUdn: includeServerUdn);
    return _saving = _saving.then((_) async {
      final tmp = File('${_file.path}.tmp');
      try {
        await tmp.writeAsString(data);
        await tmp.rename(_file.path);
      } on FileSystemException catch (error) {
        debugPrint('Could not save the playback queue: $error');
      }
    });
  }
}
