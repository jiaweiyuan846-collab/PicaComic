import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'fake_webdav.dart';

class _Picker extends FileSelectorPlatform {
  final String path;
  _Picker(this.path);

  @override
  Future<XFile?> openFile(
          {List<XTypeGroup>? acceptedTypeGroups,
          String? initialDirectory,
          String? confirmButtonText}) async =>
      XFile(path);
}

/// zip_flutter needs an isolate that exits right after it.
Future<void> _unpack(String zip, String folder) =>
    Isolate.run(() => ZipFile.openAndExtract(zip, folder));

/// Nothing is replaced here: the app writes and reads real zip files and
/// SQLite databases, and talks to a WebDAV server on this computer.
void main() {
  late Directory root;
  late FakeWebdav server;
  final manager = DownloadManager();
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
    if (zipMissing != null) return;
    SingleInstanceCookieJar('${root.path}/cookies.db');
    Directory('${root.path}/comic_source').createSync();
    appdata.settings[82] = '000000000000';
    try {
      await JsEngine().init();
    } catch (_) {
      // Another native library. Only comic sources are not loaded without it.
    }
    await HistoryManager().init();
    await LocalFavoritesManager().init();
  });
  setUp(() async {
    server = FakeWebdav();
    await server.start();
    resetSync();
    appdata.settings[22] = createLibrary().path;
    appdata.settings[45] = '';
    appdata.settings[46] = '0';
    await manager.init();
  });
  tearDown(() async {
    appdata.settings[45] = '';
    await server.stop();
    manager.dispose();
    deleteLibraries();
  });
  tearDownAll(() {
    if (zipMissing == null) {
      SingleInstanceCookieJar.instance?.dispose();
    }
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // The databases of the app stay open.
    }
  });

  /// Uploads that were started without waiting for them.
  Future<void> settle() => Future.delayed(const Duration(milliseconds: 300));

  History entry(String target, [int page = 1]) => History.fromMap({
        'type': 0,
        'time': 1700000000000,
        'title': 'title $target',
        'subtitle': '',
        'cover': '',
        'ep': 1,
        'page': page,
        'target': target,
        'readEpisode': [1],
        'max_page': 9,
      });

  FavoriteItem comic(String target) => FavoriteItem.fromJson({
        'name': 'name $target',
        'author': 'author',
        'type': 0,
        'tags': ['tag'],
        'target': target,
        'coverPath': 'cover',
        'time': '2024-01-01 00:00:00',
      });

  bool hasHistory(String target) => HistoryManager().findSync(target) != null;

  bool hasFavorite(String target) =>
      LocalFavoritesManager().folderNames.contains('folder') &&
      LocalFavoritesManager().comicExists('folder', target, 0);

  /// What a device has, all named [name].
  void add(String name) {
    HistoryManager().addHistory(entry(name));
    if (!LocalFavoritesManager().folderNames.contains('folder')) {
      LocalFavoritesManager().createFolder('folder');
    }
    LocalFavoritesManager().addComic('folder', comic(name));
    ImageFavoriteManager.add(ImageFavorite(name, '', name, 1, 1, {}));
    appdata.favoriteTags.add(name);
    File('${root.path}/comic_source/$name.js').writeAsStringSync(name);
  }

  /// Not a change by the user, so it must not be uploaded.
  void remove(String name) {
    final config = appdata.settings[45];
    appdata.settings[45] = '';
    final db = sqlite3.open('${root.path}/history.db');
    db.execute('delete from history where target = ?', [name]);
    db.execute('delete from image_favorites where id = ?', [name]);
    db.dispose();
    HistoryManager().remove(name); // clears the cache
    if (hasFavorite(name)) {
      LocalFavoritesManager()
          .deleteComicWithTarget('folder', name, const FavoriteType(0));
    }
    appdata.favoriteTags.remove(name);
    final source = File('${root.path}/comic_source/$name.js');
    if (source.existsSync()) source.deleteSync();
    appdata.settings[45] = config;
  }

  bool has(String name) {
    final parts = [
      hasHistory(name),
      hasFavorite(name),
      ImageFavoriteManager.exist(name, 1, 1),
      appdata.favoriteTags.contains(name),
      File('${root.path}/comic_source/$name.js').existsSync(),
    ];
    expect(parts.toSet(), hasLength(1), reason: 'only a part of $name: $parts');
    return parts.first;
  }

  /// A backup by the export of the app of a device that has [name].
  Future<Uint8List> backup(String name, int version, {String? theme}) async {
    final settings = List.of(appdata.settings);
    if (theme != null) appdata.settings[27] = theme;
    add(name);
    final path = await exportDataToFile(false, '${root.path}/$name.picadata',
        version: version);
    remove(name);
    appdata.settings = settings;
    await settle();
    return File(path).readAsBytesSync();
  }

  /// The same with some of its files replaced.
  Future<Uint8List> damage(
      Uint8List data, String name, List<int> content) async {
    final source = File('${root.path}/damage.zip')..writeAsBytesSync(data);
    final folder = root.createTempSync('damage-');
    await _unpack(source.path, folder.path);
    File('${folder.path}/$name')
      ..createSync(recursive: true)
      ..writeAsBytesSync(content);
    source.deleteSync();
    final zip = ZipFile.open(source.path);
    for (final file in folder.listSync(recursive: true).whereType<File>()) {
      zip.addFile(
          file.path.substring(folder.path.length + 1).replaceAll('\\', '/'),
          file.path);
    }
    zip.close();
    folder.deleteSync(recursive: true);
    return source.readAsBytesSync();
  }

  /// A database without the tables of the app.
  List<int> otherDatabase() {
    final file = File('${root.path}/other.db');
    if (file.existsSync()) file.deleteSync();
    sqlite3.open(file.path)
      ..execute('create table other (id int)')
      ..dispose();
    return file.readAsBytesSync();
  }

  Iterable<String> puts() => server.requests.where((r) => r.startsWith('PUT'));

  group('real backups', skip: zipMissing, () {
    test('downloading merges everything and uploads nothing', () async {
      server.files['/$now.picadata'] = await backup('round', now, theme: '3');
      final page = File('${manager.path}/unfinished/0.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync(png);
      appdata.settings[45] = server.config;
      expect(has('round'), isFalse);
      expect(await Webdav.downloadData(), isTrue);
      await settle();
      expect(has('round'), isTrue);
      expect(HistoryManager().findSync('round')!.page, 1);
      expect(appdata.settings[46], '$now');
      expect(appdata.settings[27], '3');
      expect(appdata.settings[45] == server.config, isTrue);
      expect(page.existsSync(), isTrue);
      expect(server.writes, isEmpty);
      remove('round');
    });

    test('existing reading progress is not replaced', () async {
      final data = await backup('progress', now);
      HistoryManager().addHistory(entry('progress', 5));
      server.files['/$now.picadata'] = data;
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(), isTrue);
      expect(HistoryManager().findSync('progress')!.page, 5);
      remove('progress');
    });

    test('an odd history entry does not make a backup unusable', () async {
      final db = sqlite3.open('${root.path}/history.db')
        ..execute("insert into history values "
            "('odd', '', '', '', 1, 0, 1, 1, '[]', 2)");
      server.files['/$now.picadata'] = await backup('odd row', now);
      db
        ..execute("delete from history where target = 'odd'")
        ..dispose();
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(), isTrue);
      expect(has('odd row'), isTrue);
      remove('odd row');
      sqlite3.open('${root.path}/history.db')
        ..execute("delete from history where target = 'odd'")
        ..dispose();
    });

    for (final (file, name) in [
      ('history.db', 'history'),
      ('local_favorite.db', 'favorites'),
      ('appdata', 'settings'),
    ]) {
      test('damaged $name change nothing and are not deleted', () async {
        final version = '/$now.picadata';
        final broken = await damage(await backup('broken', now), file,
            file == 'history.db' ? otherDatabase() : List.filled(5000, 7));
        server.files[version] = broken;
        appdata.settings[45] = server.config;
        for (int i = 0; i < 2; i++) {
          expect(await Webdav.downloadData(), isFalse);
          await settle();
          expect(appdata.settings[46], '0');
          expect(has('broken'), isFalse);
        }
        expect(await Webdav.downloadData(server.config), isFalse);
        expect(syncProblem, contains('已损坏'));
        await settle();
        expect(server.writes, isEmpty);
        // Local changes can still be uploaded.
        expect(await Webdav.uploadData(), isTrue);
        expect(server.files[version], broken);
      });
    }

    test('a merge that fails is repeated and blocks the upload', () async {
      server.files['/$now.picadata'] = await backup('locked', now);
      appdata.settings[45] = server.config;
      final lock = sqlite3.open('${root.path}/local_favorite.db')
        ..execute('BEGIN EXCLUSIVE');
      expect(await Webdav.downloadData(), isFalse);
      expect(appdata.settings[46], '0');
      expect(await Webdav.uploadData(), isFalse);
      expect(syncProblem, contains('合并失败'));
      expect(server.writes, isEmpty);
      lock
        ..execute('ROLLBACK')
        ..dispose();
      expect(await Webdav.downloadData(), isTrue);
      expect(has('locked'), isTrue);
      expect(appdata.settings[46], '$now');
      remove('locked');
    });

    test('an older backup that the user asks for is restored', () async {
      final older = '/${now - 10}.picadata';
      server.files[older] = await backup('older', now - 10, theme: '4');
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(), isTrue);
      remove('older');
      appdata.settings[46] = '${now + 100}';
      appdata.settings[27] = '1';
      // An automatic sync has nothing to do.
      expect(await Webdav.downloadData(), isTrue);
      expect(has('older'), isFalse);
      expect(await Webdav.downloadData(server.config), isTrue);
      await settle();
      expect(has('older'), isTrue);
      expect(appdata.settings[27], '4');
      expect(server.files.keys, [older]);
      expect(server.writes, isEmpty);
      remove('older');
    });

    test('the previous backup is used when the newest is damaged', () async {
      final good = await backup('good', now - 10);
      final other = await backup('other', now);
      final cases = {
        'cut off': other.sublist(0, other.length ~/ 2),
        // The end is fine, but not the content.
        'changed': Uint8List.fromList(other)
          ..fillRange(other.length ~/ 3, other.length ~/ 3 + 40, 0x55),
        'incomplete': await damage(other, 'history.db', otherDatabase()),
        'empty': Uint8List(0),
      };
      for (final MapEntry(key: name, value: data) in cases.entries) {
        for (final manual in [false, true]) {
          resetSync();
          appdata.settings[46] = '0';
          appdata.settings[45] = server.config;
          server.files
            ..clear()
            ..['/${now - 10}.picadata'] = good
            ..['/$now.picadata'] = data;
          expect(
              await Webdav.downloadData(manual ? server.config : null), isTrue,
              reason: name);
          expect(syncProblem, contains('较早的一份'), reason: name);
          expect(has('good'), isTrue, reason: name);
          expect(has('other'), isFalse, reason: name);
          expect(await Webdav.uploadData(), isTrue, reason: name);
          expect(server.files['/$now.picadata'], data, reason: name);
          remove('good');
        }
      }
    });

    test('nothing, damaged, denied and offline are told apart', () async {
      expect(await Webdav.downloadData(server.config), isFalse);
      expect(syncProblem, contains('没有备份'));
      server.failure = 'denied';
      expect(await Webdav.downloadData(server.config), isFalse);
      expect(syncProblem, contains('账号'));
      server.failure = '';
      server.files['/$now.picadata'] = [1, 2, 3];
      expect(await Webdav.downloadData(server.config), isFalse);
      expect(syncProblem, contains('已损坏'));
      final config = server.config;
      await server.stop();
      expect(await Webdav.downloadData(config), isFalse);
      expect(syncProblem, contains('网络'));
      await server.start();
      appdata.settings[45] = server.config;
      server.files.clear();
      expect(await Webdav.downloadData(), isTrue);
      expect(syncProblem, isNull);
    });

    test('a backup that arrives during a session is kept and merged', () async {
      final first = '/${now - 20}.picadata';
      server.files[first] = await backup('first', now - 20);
      final foreign = await backup('foreign', now - 10);
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(), isTrue);
      server.files['/${now - 10}.picadata'] = foreign;
      add('mine');
      expect(await Webdav.uploadData(), isTrue);
      await settle();
      expect(server.files[first], isNotNull);
      expect(server.files['/${now - 10}.picadata'], foreign);
      for (final name in ['first', 'foreign', 'mine']) {
        expect(has(name), isTrue);
        remove(name);
      }
      // A new device gets the changes of both.
      resetSync();
      appdata.settings[46] = '0';
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(), isTrue);
      expect([has('first'), has('foreign'), has('mine')], [true, true, true]);
      ['first', 'foreign', 'mine'].forEach(remove);
    });

    test('a backup that arrives during an upload is merged after it', () async {
      final foreign = await backup('late', now + 50);
      appdata.settings[45] = server.config;
      server.onRequest = (request) {
        if (request.startsWith('MOVE')) {
          server.onRequest = null;
          server.files['/${now + 50}.picadata'] = foreign;
        }
      };
      expect(await Webdav.uploadData(), isTrue);
      for (int i = 0; i < 20 && puts().length < 2; i++) {
        await settle();
      }
      await settle();
      expect(server.files['/${now + 50}.picadata'], foreign);
      expect(has('late'), isTrue);
      expect(puts(), hasLength(2));
      remove('late');
    });

    test('damaging the backup while saving it keeps the previous one',
        () async {
      appdata.settings[45] = server.config;
      expect(await Webdav.uploadData(), isTrue);
      final good = server.files.keys.single;
      final data = server.files[good];
      server.failure = 'corrupt';
      expect(await Webdav.uploadData(), isFalse);
      expect(server.files[good], data);
    });

    group('importing a file', () {
      File page(String name) => File('${manager.path}/$name')
        ..createSync(recursive: true)
        ..writeAsBytesSync(png);

      /// A backup with one downloaded comic.
      Future<String> withDownloads() async {
        final library = manager.path!;
        final other = createLibrary();
        manager.dispose();
        appdata.settings[22] = other.path;
        await manager.init();
        final db = sqlite3.open('${other.path}/download.db');
        db.execute("insert into download values ('new','','',0,'new',1,'{}')");
        db.dispose();
        page('new/0.png');
        final path = await exportDataToFile(true, '${root.path}/full.picadata');
        manager.dispose();
        appdata.settings[22] = library;
        await manager.init();
        return path;
      }

      void own(String name) {
        final db = sqlite3.open('${manager.path}/download.db');
        db.execute(
            "insert into download values ('$name','','',0,'$name',1,'{}')");
        db.dispose();
      }

      for (final standard in [false, true]) {
        test(
            'replaces the downloads and nothing else'
            '${standard ? ', in the default directory' : ''}', () async {
          if (standard) expect(await manager.updatePath(''), 'ok');
          final path = await withDownloads();
          page('old/0.png');
          own('old');
          final private = page('my own folder/photo.png');
          FileSelectorPlatform.instance = _Picker(path);
          expect(await importData(), isTrue);
          await settle();
          expect(File('${manager.path}/new/0.png').readAsBytesSync(), png);
          expect(manager.isExists('new'), isTrue);
          expect(manager.isExists('old'), isFalse);
          expect(Directory('${manager.path}/old').existsSync(), isFalse);
          expect(private.existsSync(), isTrue);
          expect(
              Directory(manager.path!)
                  .listSync()
                  .where((e) => e.path.contains('.pica-')),
              isEmpty);
        });
      }

      test('a damaged file keeps the downloads', () async {
        final data = File(await withDownloads()).readAsBytesSync();
        final old = page('old/0.png');
        own('old');
        final file = File('${root.path}/damaged.picadata');
        FileSelectorPlatform.instance = _Picker(file.path);
        for (final broken in [
          data.sublist(0, data.length - 30),
          await damage(data, 'history.db', otherDatabase()),
          await damage(data, 'local_favorite.db', List.filled(5000, 7)),
        ]) {
          file.writeAsBytesSync(broken);
          expect(await importData(), isFalse);
          await settle();
          expect(old.existsSync(), isTrue);
          expect(manager.isExists('old'), isTrue);
          expect(File('${manager.path}/new/0.png').existsSync(), isFalse);
        }
      });

      test('a failure after replacing the downloads puts them back', () async {
        final path = await withDownloads();
        final old = page('old/0.png');
        own('old');
        FileSelectorPlatform.instance = _Picker(path);
        appdata.settings[46] = '7';
        final source = File('${root.path}/comic_source/keep.js')
          ..writeAsStringSync('keep');
        // The settings can not be written, which happens at the end.
        final settings = File('${root.path}/settings');
        if (settings.existsSync()) settings.deleteSync();
        final block = Directory(settings.path)..createSync();
        expect(await importData(), isFalse);
        block.deleteSync();
        expect(appdata.settings[46], '7');
        expect(source.readAsStringSync(), 'keep');
        expect(old.existsSync(), isTrue);
        expect(manager.isExists('old'), isTrue);
        expect(manager.isExists('new'), isFalse);
        expect(Directory('${manager.path}/new').existsSync(), isFalse);
        expect(await importData(), isTrue);
        expect(manager.isExists('new'), isTrue);
      });

      test('a library that contains the app data is not replaced', () async {
        final path = await withDownloads();
        manager.dispose();
        appdata.settings[22] = root.path;
        await manager.init();
        final source = File('${root.path}/comic_source/keep.js')
          ..writeAsStringSync('keep');
        FileSelectorPlatform.instance = _Picker(path);
        expect(await importData(), isFalse);
        await settle();
        expect(File('${root.path}/history.db').existsSync(), isTrue);
        expect(source.existsSync(), isTrue);
        source.deleteSync();
      });
    });
  });
}
