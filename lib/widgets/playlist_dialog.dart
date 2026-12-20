// BSD 3-Clause License
//
// Copyright (c) 2026, Isaac Mushinsky
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//
// 1. Redistributions of source code must retain the above copyright notice, this
//    list of conditions and the following disclaimer.
//
// 2. Redistributions in binary form must reproduce the above copyright notice,
//    this list of conditions and the following disclaimer in the documentation
//    and/or other materials provided with the distribution.
//
// 3. Neither the name of the copyright holder nor the names of its
//    contributors may be used to endorse or promote products derived from
//    this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
// FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
// DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
// SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
// CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
// OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

/// Dismissing cancels the operation. Only an explicit alternative returns false.
Future<bool?> confirmPlaylistAction(BuildContext context, String title, String message, String action,
    {String? alternative}) =>
    showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(autofocus: true, onPressed: () => Navigator.pop(dialog), child: const Text('Cancel')),
          if (alternative != null)
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(alternative)),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(action)),
        ],
      ),
    );

/// A server rejecting an action is different from losing its reply.
bool playlistInterrupted(Object error) {
  if (error case PlaylistReferenceException(cause: final cause?)) return playlistInterrupted(cause);
  return isRendererConnectionError(error) ||
      (error is UpnpActionException && error.code == null &&
          (error.httpStatus == 200 || error.httpStatus == 429 || (error.httpStatus ?? 0) >= 500));
}

Future<bool> retryPlaylistAction(BuildContext context, String message) async =>
    await confirmPlaylistAction(context, 'Playlist action interrupted', message, 'Retry') == true;

/// Only reads may be repeated here. A write may already have reached the server.
Future<T> readPlaylistWithRetry<T>(BuildContext context, String message, Future<T> Function() read,
    {bool Function()? active}) async {
  while (true) {
    try {
      return await read();
    } on Object catch (error) {
      if (!context.mounted || active?.call() == false) rethrow;
      if (!playlistInterrupted(error) && error is! FormatException) rethrow;
      final retry = await retryPlaylistAction(context, message);
      if (!retry || !context.mounted || active?.call() == false) rethrow;
    }
  }
}
