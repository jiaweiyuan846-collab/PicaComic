import 'dart:io';
import 'dart:isolate';
import 'package:sqlite3/sqlite3.dart';
import 'fingerprint.dart';

/// Recycle by renaming on the same volume. Keep the original row, including
/// chapter metadata and download date. No writes to favorites or history.
class RecycleBin {
  final Database db;
  final String root;
  final String Function(String) sanitize;
  final bool Function() busy;
  final ExpectedLayout? Function(String id, String json)? expectedOf;
  RecycleBin(this.db, this.root, this.sanitize, this.busy, [this.expectedOf]);
  static const _columns = 'id,title,subtitle,time,directory,size,json';
  bool get exists => db
      .select(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='library_bin'")
      .isNotEmpty;
  List<Row> get entries =>
      exists ? db.select('SELECT * FROM library_bin ORDER BY token DESC') : [];
  bool _missing(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.notFound;
  String _slot(int token) => '$root/.pica-recycle-$token';
  void _guard() {
    if (busy()) throw StateError('请等待下载结束，或重新打开查重页');
  }

  String _dirKey(String name) {
    var key = sanitize(name);
    if (Platform.isWindows) {
      key = key.replaceFirst(RegExp(r'[.\s]+$'), '');
    }
    return key.toLowerCase();
  }

  void _verify(Volume v) {
    final rows = db.select('SELECT id,directory,json FROM download').where((r) =>
        _dirKey(r['directory'] as String) == _dirKey(v.directory));
    if (!v.complete || rows.length != 1 || rows.single['id'] != v.id) {
      throw StateError('下载记录变化或目录共用，请重新扫描');
    }
    if (expectedOf != null) {
      final layout = expectedOf!(v.id, rows.single['json'] as String);
      if (layout != null && !volumeMatchesExpected(v, layout)) {
        throw StateError('下载记录变化或目录共用，请重新扫描');
      }
    }
    final dir = childPath(root, v.directory);
    for (final p in v.pages) {
      final file = '$dir/${p.path}';
      if (FileSystemEntity.typeSync(file, followLinks: false) !=
          FileSystemEntityType.file) {
        throw StateError('文件异常');
      }
      final stat = FileStat.statSync(file);
      if (stat.size != p.bytes ||
          stat.modified.microsecondsSinceEpoch != p.modified) {
        throw StateError('内容变化，请重新扫描');
      }
    }
  }

  void move(Volume keep, Volume other) {
    _guard();
    if (keep.id == other.id || !compare(keep, other).identical) {
      throw StateError('仅可移入正文完全相同的副本');
    }
    _verify(keep);
    _verify(other);
    final token = DateTime.now().microsecondsSinceEpoch;
    final path = _slot(token);
    if (!_missing(path)) throw StateError('回收站位置冲突');
    db.execute(
        'CREATE TABLE IF NOT EXISTS library_bin(token INTEGER PRIMARY KEY, bytes INTEGER, keeper TEXT, pending INTEGER, id TEXT UNIQUE,title,subtitle,time,directory,size,json)');
    // Persist intent before renaming so an interrupted operation is reversible.
    db.execute(
        'INSERT INTO library_bin SELECT ?,?,?,1,$_columns FROM download WHERE id=?',
        [token, other.bytes, keep.id, other.id]);
    final from = childPath(root, other.directory);
    try {
      Directory(from).renameSync(path);
      _transaction(() {
        db.execute('DELETE FROM download WHERE id=?', [other.id]);
        db.execute('UPDATE library_bin SET pending=0 WHERE token=?', [token]);
      });
    } catch (_) {
      recover();
      rethrow;
    }
  }

  void _transaction(void Function() action) {
    db.execute('BEGIN IMMEDIATE');
    try {
      action();
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  void recover() {
    if (!exists) return;
    for (final row in db.select('SELECT * FROM library_bin WHERE pending!=0')) {
      final path = _slot(row['token']);
      final name = sanitize(row['directory']);
      if (name.isEmpty ||
          name.startsWith('.') ||
          name.contains(RegExp(r'[/\\:]'))) {
        continue;
      }
      final original = '$root/$name';
      final moving = row['pending'] == 1;
      final from = moving ? path : original, to = moving ? original : path;
      if (!_missing(from) &&
          _missing(to) &&
          FileSystemEntity.typeSync(from, followLinks: false) ==
              FileSystemEntityType.directory) {
        Directory(from).renameSync(to);
      }
      if (_missing(from) && !_missing(to)) {
        db.execute(
            moving
                ? 'DELETE FROM library_bin WHERE token=?'
                : 'UPDATE library_bin SET pending=0 WHERE token=?',
            [row['token']]);
      }
    }
  }

  /// Re-read both volumes without the cache before permanent removal.
  Future<void> purge(int token, bool Function() active) async {
    _guard();
    final row = db.select(
        'SELECT * FROM library_bin WHERE token=? AND pending=0',
        [token]).single;
    final keeper = db.select(
        'SELECT directory,json FROM download WHERE id=?',
        [row['keeper']]).single;
    final name = sanitize(keeper['directory']);
    final keepExpected =
        expectedOf?.call(row['keeper'] as String, keeper['json'] as String);
    final recycledExpected =
        expectedOf?.call(row['id'] as String, row['json'] as String);
    final checked = await _checkFiles(
      root,
      token,
      row['keeper'],
      name,
      keepExpected: keepExpected,
      recycledExpected: recycledExpected,
    );
    if (!active()) return;
    _guard();
    if (!checked.identical ||
        checked.b.bytes != row['bytes'] ||
        db.select('SELECT 1 FROM library_bin WHERE token=? AND pending=0',
            [token]).isEmpty) {
      throw StateError('保留版本缺失或文件已变化');
    }
    _verify(checked.a);
    final folder =
        Directory(childPath(root, checked.b.directory, recycled: token));
    final files = <File>[];
    final dirs = <Directory>[];
    final pages = {for (final p in checked.b.pages) p.path: p};
    for (final entry in folder.listSync(recursive: true, followLinks: false)) {
      final relative =
          entry.path.substring(folder.path.length + 1).replaceAll('\\', '/');
      if (entry is Directory && int.tryParse(relative) != null) {
        dirs.add(entry);
        continue;
      }
      if (entry is! File) throw StateError('回收站内容变化');
      final p = pages.remove(relative);
      if (p == null) {
        if (!RegExp(r'^cover\.(jpg|jpeg|png|webp)$', caseSensitive: false)
            .hasMatch(relative)) {
          throw StateError('额外文件');
        }
      } else if (entry.lengthSync() != p.bytes ||
          entry.lastModifiedSync().microsecondsSinceEpoch != p.modified) {
        throw StateError('页面已变化');
      }
      files.add(entry);
    }
    if (pages.isNotEmpty) throw StateError('页面丢失');
    // Never recursively remove unknown files or follow links.
    for (final file in files) {
      file.deleteSync();
    }
    for (final dir in dirs) {
      dir.deleteSync();
    }
    folder.deleteSync();
    db.execute('DELETE FROM library_bin WHERE token=?', [token]);
  }

  void undo(int token) {
    _guard();
    final row = db.select(
        'SELECT * FROM library_bin WHERE token=? AND pending=0',
        [token]).single;
    final name = sanitize(row['directory']);
    final target = '$root/$name', path = _slot(token);
    if (name.isEmpty ||
        name.startsWith('.') ||
        name.contains(RegExp(r'[/\\:]')) ||
        !_missing(target) ||
        db.select('SELECT id,directory FROM download').any((r) =>
            r['id'] == row['id'] ||
            _dirKey(r['directory'] as String) == _dirKey(name)) ||
        FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw StateError('文件缺失或原位置已占用，无法覆盖');
    }
    db.execute('UPDATE library_bin SET pending=2 WHERE token=?', [token]);
    try {
      Directory(path).renameSync(target);
      _transaction(() {
        db.execute(
            'INSERT INTO download ($_columns) SELECT $_columns FROM library_bin WHERE token=?',
            [token]);
        db.execute('DELETE FROM library_bin WHERE token=?', [token]);
      });
    } catch (_) {
      recover();
      rethrow;
    }
  }
}

Future<Comparison> _checkFiles(
        String root, int token, String keeper, String name,
        {ExpectedLayout? keepExpected, ExpectedLayout? recycledExpected}) =>
    Isolate.run(() {
      BookInput input(String id, String directory) =>
          (id: id, title: '', source: '', language: '未知', directory: directory);
      final keep =
          scanVolume(root, input(keeper, name), null, expected: keepExpected);
      final recycled = scanVolume(
          root, input('bin', '.pica-recycle-$token'), null,
          recycled: token, expected: recycledExpected);
      return compare(keep, recycled);
    });
