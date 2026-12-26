import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:sqlite3/sqlite3.dart';

class CacheManager {
  static String get cachePath => '${App.cachePath}/cache';

  static CacheManager? instance;

  late Database _db;

  int? _currentSize;

  /// size in bytes
  int get currentSize => _currentSize ?? 0;

  int dir = 0;

  int _limitSize = 2 * 1024 * 1024 * 1024;

  int get limitSize => _limitSize;

  CacheManager._create(){
    Directory(cachePath).createSync(recursive: true);
    _db = sqlite3.open('${App.dataPath}/cache.db');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS cache (
        key TEXT PRIMARY KEY NOT NULL,
        dir TEXT NOT NULL,
        name TEXT NOT NULL,
        expires INTEGER NOT NULL,
        type TEXT
      )
    ''');
    // 旧版本的表中没有type字段，需要添加
    try {
      _db.execute('''
        ALTER TABLE cache ADD COLUMN type TEXT
      ''');
    } catch (e) {
      // ignore
    }
    _db.execute('CREATE INDEX IF NOT EXISTS cache_expires ON cache (expires)');
    _measure();
  }

  Future<void> _measure() async {
    try {
      _currentSize = await compute((path) => Directory(path).size, cachePath);
    } catch (e) {
      // files may be removed while measuring, try again at the next check
    }
  }

  /// Checking after every image would block loading, the limits are not exact.
  static const _checkInterval = 50;

  static const _maxCount = 2000;

  int _written = 0;

  /// Files that are not complete yet, as `dir/name`. Nothing else may delete
  /// them: the rest would be written to a new file, which then looks complete.
  final _writing = <String>{};

  /// Returns its size, or null if it is in use and can not be deleted.
  Future<int?> _delete(File file) async {
    try {
      final size = await file.length();
      await file.delete();
      return size;
    } on PathNotFoundException {
      return 0;
    } on FileSystemException {
      return null;
    }
  }

  Future<void> _onWritten(int bytes) async {
    if (_currentSize != null) {
      _currentSize = _currentSize! + bytes;
    }
    if (++_written % _checkInterval == 0 || currentSize > _limitSize) {
      await checkCache();
    }
  }

  factory CacheManager() => instance ??= CacheManager._create();

  /// set cache size limit in MB
  void setLimitSize(int size){
    _limitSize = size * 1024 * 1024;
  }

  void setType(String key, String? type){
    _db.execute('''
      UPDATE cache
      SET type = ?
      WHERE key = ?
    ''', [type, key]);
  }

  String? getType(String key){
    var res = _db.select('''
      SELECT type FROM cache
      WHERE key = ?
    ''', [key]);
    if(res.isEmpty){
      return null;
    }
    return res.first[0];
  }

  Future<void> writeCache(String key, Uint8List data, [int duration = 7 * 24 * 60 * 60 * 1000]) async{
    this.dir++;
    this.dir %= 100;
    var dir = this.dir;
    var name = md5.convert(Uint8List.fromList(key.codeUnits)).toString();
    var file = File('$cachePath/$dir/$name');
    while(await file.exists()){
      name = md5.convert(Uint8List.fromList(name.codeUnits)).toString();
      file = File('$cachePath/$dir/$name');
    }
    _writing.add('$dir/$name');
    try {
      await file.create(recursive: true);
      await file.writeAsBytes(data);
    } finally {
      _writing.remove('$dir/$name');
    }
    var expires = DateTime.now().millisecondsSinceEpoch + duration;
    _db.execute('''
      INSERT OR REPLACE INTO cache (key, dir, name, expires) VALUES (?, ?, ?, ?)
    ''', [key, dir.toString(), name, expires]);
    await _onWritten(data.length);
  }

  Future<CachingFile> openWrite(String key) async{
    this.dir++;
    this.dir %= 100;
    var dir = this.dir;
    var name = md5.convert(Uint8List.fromList(key.codeUnits)).toString();
    var file = File('$cachePath/$dir/$name');
    while(await file.exists()){
      name = md5.convert(Uint8List.fromList(name.codeUnits)).toString();
      file = File('$cachePath/$dir/$name');
    }
    _writing.add('$dir/$name');
    try {
      await file.create(recursive: true);
    } catch (_) {
      _writing.remove('$dir/$name');
      rethrow;
    }
    return CachingFile._(key, dir.toString(), name, file);
  }

  Future<String?> findCache(String key) async{
    var res = _db.select('''
      SELECT * FROM cache
      WHERE key = ?
    ''', [key]);
    if(res.isEmpty){
      return null;
    }
    var row = res.first;
    var dir = row[1] as String;
    var name = row[2] as String;
    var file = File('$cachePath/$dir/$name');
    if(await file.exists()){
      return file.path;
    }
    return null;
  }

  bool _isChecking = false;

  Future<void> checkCache() async{
    if(_isChecking){
      return;
    }
    _isChecking = true;
    try {
      await _clean();
    } finally {
      _isChecking = false;
    }
  }

  Future<void> _clean() async{
    if(_currentSize == null) {
      await _measure();
    }
    var res = _db.select('''
      SELECT * FROM cache
      WHERE expires < ?
    ''', [DateTime.now().millisecondsSinceEpoch]);
    for(var row in res){
      var key = row[0] as String;
      var dir = row[1] as String;
      var name = row[2] as String;
      var size = await _delete(File('$cachePath/$dir/$name'));
      if(size == null) continue; // the next check tries it again
      _currentSize = currentSize - size;
      _db.execute('''
        DELETE FROM cache
        WHERE key = ? AND dir = ? AND name = ?
      ''', [key, dir, name]);
    }

    int count = 0;
    var res2 = _db.select('''
      SELECT COUNT(*) FROM cache
    ''');
    if(res2.isNotEmpty){
      count = res2.first[0] as int;
    }

    while((currentSize > _limitSize || count > _maxCount) && count > 0){
      var res = _db.select('''
        SELECT * FROM cache
        ORDER BY expires ASC
        limit 10
      ''');
      for(var row in res){
        var key = row[0] as String;
        var dir = row[1] as String;
        var name = row[2] as String;
        var size = await _delete(File('$cachePath/$dir/$name'));
        if(size == null) return; // the next check goes on
        _db.execute('''
          DELETE FROM cache
          WHERE key = ? AND dir = ? AND name = ?
        ''', [key, dir, name]);
        _currentSize = currentSize - size;
        count--;
        if(currentSize <= _limitSize && count <= _maxCount){
          break;
        }
      }
    }
  }

  Future<void> delete(String key) async{
    var res = _db.select('''
      SELECT * FROM cache
      WHERE key = ?
    ''', [key]);
    if(res.isEmpty){
      return;
    }
    var row = res.first;
    var dir = row[1] as String;
    var name = row[2] as String;
    var fileSize = await _delete(File('$cachePath/$dir/$name')) ?? 0;
    _db.execute('''
      DELETE FROM cache
      WHERE key = ?
    ''', [key]);
    if(_currentSize != null) {
      _currentSize = _currentSize! - fileSize;
    }
  }

  /// Images that are loading right now are not affected.
  Future<void> clear() async {
    _db.execute('''
      DELETE FROM cache
    ''');
    _currentSize = 0;
    final root = Directory(cachePath)..createSync(recursive: true);
    final left = await Future.wait([
      for (final file in root.listSync(recursive: true).whereType<File>())
        if (!_writing.contains('${file.parent.name}/${file.name}'))
          _delete(file)
    ]);
    if (left.contains(null)) {
      throw FileSystemException('Some files are in use', cachePath);
    }
  }

  Future<void> deleteKeyword(String keyword) async{
    var res = _db.select('''
      SELECT * FROM cache
      WHERE key LIKE ?
    ''', ['%$keyword%']);
    for(var row in res){
      var key = row[0] as String;
      var dir = row[1] as String;
      var name = row[2] as String;
      var fileSize = await _delete(File('$cachePath/$dir/$name')) ?? 0;
      _db.execute('''
        DELETE FROM cache
        WHERE key = ?
      ''', [key]);
      if(_currentSize != null) {
        _currentSize = _currentSize! - fileSize;
      }
    }
  }
}

class CachingFile{
  CachingFile._(this.key, this.dir, this.name, this.file);

  final String key;

  final String dir;

  final String name;

  final File file;

  final _buffer = BytesBuilder(copy: false);

  int _length = 0;

  Future<void> writeBytes(List<int> data) async{
    _buffer.add(data);
    _length += data.length;
    if(_buffer.length > 1024 * 1024){
      await file.writeAsBytes(_buffer.takeBytes(), mode: FileMode.append);
    }
  }

  Future<void> close() async{
    if(_buffer.isNotEmpty){
      await file.writeAsBytes(_buffer.takeBytes(), mode: FileMode.append);
    }
    CacheManager()._writing.remove('$dir/$name');
    CacheManager()._db.execute('''
      INSERT OR REPLACE INTO cache (key, dir, name, expires) VALUES (?, ?, ?, ?)
    ''', [key, dir, name, DateTime.now().millisecondsSinceEpoch + 7 * 24 * 60 * 60 * 1000]);
    await CacheManager()._onWritten(_length);
  }

  Future<void> cancel() async{
    await file.deleteIgnoreError();
    CacheManager()._writing.remove('$dir/$name');
  }

  void reset() {
    _buffer.clear();
    _length = 0;
    if(file.existsSync()) {
      file.deleteSync();
    }
  }
}
