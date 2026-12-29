import 'dart:convert';
import 'dart:io';

import 'package:cookie_jar/cookie_jar.dart' show SerializableCookie;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:sqlite3/sqlite3.dart';

import 'foundation/log.dart';

/// Read the old FileStorage format without invoking its automatic deletion
/// of malformed files. Each directory is independent and can be retried.
void migrateLegacySessions(String root, String database) {
  for (final name in ['cookies', 'eh_cookies', 'comic_source/cookies']) {
    try {
      final folder = Directory('$root/$name');
      if (FileSystemEntity.isLinkSync(folder.parent.path) ||
          FileSystemEntity.isLinkSync(folder.path) ||
          !folder.existsSync()) {
        continue;
      }
      final conflict = File('${folder.path}/.migration-conflict');
      if (FileSystemEntity.typeSync(conflict.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        continue;
      }
      final entries = folder.listSync(followLinks: false);
      var storage = folder;
      if (entries.length == 1 && entries.single is Directory) {
        final nested = entries.single as Directory;
        if (nested.uri.pathSegments.lastWhere((s) => s.isNotEmpty) != 'ie0_ps1') {
          throw const FormatException();
        }
        storage = nested;
      }
      final files = <File, String>{};
      for (final item in storage.listSync(followLinks: false)) {
        if (item is! File) throw const FormatException();
        files[item] = item.readAsStringSync();
      }
      if (files.isEmpty) continue;
      final records = _decode({
        for (final file in files.keys) file.uri.pathSegments.last: files[file]!,
      });
      if (!_transfer(database, records)) {
        // Preserve the originals without letting an explicit logout turn
        // a known conflict into a seemingly new session on the next launch.
        conflict.createSync(exclusive: true);
        continue;
      }
      // Only remove these exact files if the originals are still unchanged.
      if (files.entries.any((e) => FileSystemEntity.isLinkSync(e.key.path) ||
          e.key.readAsStringSync() != e.value)) {
        throw const FormatException();
      }
      for (final file in files.keys) {
        file.deleteSync();
      }
      if (storage != folder) storage.deleteSync();
      folder.deleteSync();
    } catch (_) {
      // Neither database errors nor parse errors may expose session contents.
      Log.warning('Init', 'Legacy session migration will retry on startup.');
    }
  }
}

List<List<Object?>> _decode(Map<String, String> files) {
  final records = <List<Object?>>[];
  final hosts = (jsonDecode(files.remove('.index')!) as List).cast<String>();
  final domains = jsonDecode(files.remove('.domains') ?? '{}') as Map;
  void collect(String host, Map paths, {required bool shared}) {
    if (host.isEmpty || Uri.tryParse('https://$host')?.host != host) {
      throw const FormatException();
    }
    paths.forEach((path, cookies) {
      final scope = path == '' ? '/' : path as String;
      if (!scope.startsWith('/')) throw const FormatException();
      (cookies as Map).forEach((name, value) {
        final entry = SerializableCookie.fromJson(value);
        final cookie = entry.cookie;
        if (cookie.name != name ||
            (cookie.path != null && cookie.path != path) ||
            (shared
                ? cookie.domain?.replaceFirst(RegExp(r'^\.'), '') != host
                : cookie.domain != null)) {
          throw const FormatException();
        }
        if (entry.isExpired()) return;
        final age = cookie.maxAge;
        final expires = age == null
            ? cookie.expires?.millisecondsSinceEpoch
            : (entry.createTimeStamp + age) * 1000;
        records.add([
          name,
          cookie.value,
          shared ? '.$host' : host,
          scope,
          expires,
          cookie.secure ? 1 : 0,
          cookie.httpOnly ? 1 : 0,
        ]);
      });
    });
  }

  for (final domain in domains.keys) {
    collect(domain, domains[domain], shared: true);
  }
  for (final host in hosts) {
    final text = files.remove(host);
    if (text != null) {
      collect(host, jsonDecode(text), shared: false);
    } else if (!domains.keys.any((d) => host == d || host.endsWith('.$d'))) {
      throw const FormatException();
    }
  }
  if (files.isNotEmpty) throw const FormatException();
  return records;
}

// False is a pre-existing conflict. I/O and verification errors must retry.
bool _transfer(String path, List<List<Object?>> records) {
  bool matches(Database db, {bool allowMissing = false}) {
    for (final row in records) {
      final domain = row[2] as String;
      final host = domain.startsWith('.') ? domain.substring(1) : domain;
      final stored = db.select('''
        SELECT name, value, domain, path, expires, secure, httpOnly FROM cookies
        WHERE name = ? AND domain COLLATE NOCASE IN (?, ?) AND path = ?
      ''', [row[0], host, '.$host', row[3]]);
      if (stored.isEmpty && allowMissing) continue;
      if (stored.length != 1 || !listEquals(stored.first.values.toList(), row)) {
        return false;
      }
    }
    return true;
  }

  final db = sqlite3.open(path, mode: OpenMode.readWrite);
  try {
    db.execute('BEGIN IMMEDIATE');
    if (!matches(db, allowMissing: true)) return false;
    for (final row in records) {
      db.execute('''
        INSERT OR IGNORE INTO cookies
        (name, value, domain, path, expires, secure, httpOnly)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      ''', row);
    }
    if (!matches(db)) throw const FormatException();
    db.execute('COMMIT');
  } finally {
    db.dispose();
  }
  final persisted = sqlite3.open(path, mode: OpenMode.readOnly);
  try {
    if (!matches(persisted)) throw const FormatException();
    return true;
  } finally {
    persisted.dispose();
  }
}
