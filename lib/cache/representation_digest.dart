import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// RFC 9530 identifies the complete representation, including on HEAD.
abstract final class RepresentationDigest {
  static final _sha256 = RegExp(r'^sha-256=:([A-Za-z0-9+/]{43}=):$');

  static void request(HttpHeaders headers) {
    headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    headers.set('want-repr-digest', 'sha-256=10');
  }

  static Digest? read(HttpHeaders headers) {
    final encoding = headers[HttpHeaders.contentEncodingHeader]?.firstOrNull;
    if (encoding != null && encoding != 'identity') return null;
    final fields = headers['repr-digest']?.join(',');
    if (fields == null) return null;
    Digest? result;
    for (final field in fields.split(',')) {
      final member = field.trim();
      if (!member.startsWith('sha-256=')) continue;
      final match = _sha256.firstMatch(member);
      if (result != null || match == null) return null;
      try {
        result = Digest(base64Decode(match[1]!));
      } on FormatException {
        return null;
      }
    }
    return result;
  }
}
