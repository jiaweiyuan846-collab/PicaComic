import 'dart:convert';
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
    await Webdav.idle;
    await server.stop();
    manager.dispose();
    await deleteLibraries();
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
  Future<void> settle() => Webdav.idle;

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

  /// The same after a [change] in the folder with its files.
  Future<Uint8List> repack(
      Uint8List data, void Function(Directory folder) change) async {
    final source = File('${root.path}/damage.zip')..writeAsBytesSync(data);
    final folder = root.createTempSync('damage-');
    await _unpack(source.path, folder.path);
    change(folder);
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

  /// The same with some of its files replaced.
  Future<Uint8List> damage(Uint8List data, String name, List<int> content) =>
      repack(
          data,
          (folder) => File('${folder.path}/$name')
            ..createSync(recursive: true)
            ..writeAsBytesSync(content));

  /// A database that is changed or filled by [run].
  List<int> database(void Function(Database db) run, [List<int>? from]) {
    final file = File('${root.path}/edited.db');
    if (file.existsSync()) file.deleteSync();
    if (from != null) file.writeAsBytesSync(from);
    final db = sqlite3.open(file.path);
    run(db);
    db.dispose();
    return file.readAsBytesSync();
  }

  /// Favorites with one [folder].
  List<int> favorites(String folder, String target) => database((db) => db
    ..execute('create table "$folder" (target text, name TEXT, author TEXT, '
        'type int, tags TEXT, cover_path TEXT, time TEXT, display_order int, '
        'primary key (target, type))')
    ..execute('insert into "$folder" values (?, ?, ?, 0, ?, ?, ?, 0)',
        [target, 'name $target', '', 'tag', '', '2024-01-01 00:00:00']));

  final site = Uri.parse('https://cookie.test/');

  void setCookie(String value) => SingleInstanceCookieJar.instance!
      .saveFromResponse(site, [Cookie('id', value)]);

  String? cookie() => SingleInstanceCookieJar.instance!
      .loadForRequest(site)
      .firstOrNull
      ?.value;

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

    test('history in other formats is converted or skipped', () async {
      const odd = {
        'empty list': "1, 0, 1, 1, '[]', 2",
        'list': "2, 0, 1, 3, '[1, 2]', 9",
        'null': '3, 0, 1, 1, NULL, 2',
        'own': "4, 0, 1, 1, '[7]', 9",
        'garbage': "5, 0, 1, 1, 'what', 2",
        'no page': "6, 0, 1, NULL, '', 2",
        'bad time': "'later', 0, 1, 1, '', 2",
      };
      final db = sqlite3.open('${root.path}/history.db');
      void clear() {
        for (final target in odd.keys) {
          db.execute('delete from history where target = ?', [target]);
        }
        HistoryManager().updateCache();
      }

      odd.forEach((target, row) => db
          .execute("insert into history (target, title, subtitle, cover, "
              "time, type, ep, page, readEpisode, max_page) "
              "values ('$target', '', '', '', $row)"));
      server.files['/$now.picadata'] = await backup('odd row', now);
      clear();
      HistoryManager().addHistory(entry('own', 5));
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(), isTrue);
      expect(syncProblem, contains('无法识别的历史记录已跳过: 3'));
      expect(has('odd row'), isTrue);
      final all = {for (final h in HistoryManager().getAll()) h.target: h};
      expect(HistoryManager().unreadable, 0);
      expect(all.keys, containsAll(['empty list', 'list', 'null', 'own']));
      expect(all.keys.where(['garbage', 'no page', 'bad time'].contains),
          isEmpty);
      expect(all['empty list']!.readEpisode, isEmpty);
      expect(all['list']!.readEpisode, {1, 2});
      expect(all['list']!.page, 3);
      // The position of this device, and the chapters read on any of them.
      expect(all['own']!.page, 5);
      expect(all['own']!.readEpisode, {1, 7});
      expect(
          db.select("select readEpisode from history where target = 'list'")
              .first['readEpisode'],
          '1,2');
      remove('odd row');
      clear();
      db.dispose();
    });

    test('an unreadable entry does not hide the rest of the history', () async {
      final db = sqlite3.open('${root.path}/history.db');
      HistoryManager().addHistory(entry('fine'));
      // What earlier versions merged without a check.
      db
        ..execute("insert into history (target, title, subtitle, cover, "
            "time, type, ep, page, readEpisode, max_page) values "
            "('merged', '', '', '', 1, 0, 1, 4, '[]', 2)")
        ..execute("insert into history (target, title, subtitle, cover, "
            "time, type, ep, page, readEpisode, max_page) values "
            "('unreadable', '', '', '', 9e18, 0, NULL, 1, '', 2)");
      HistoryManager().updateCache();
      expect(HistoryManager().getAll().map((h) => h.target),
          containsAll(['fine', 'merged']));
      expect(HistoryManager().unreadable, 1);
      expect(HistoryManager().getRecent().map((h) => h.target),
          isNot(contains('unreadable')));
      expect(HistoryManager().findSync('merged')!.page, 4);
      expect(HistoryManager().findSync('unreadable'), isNull);
      expect(HistoryManager().getWeekData(7), hasLength(7));
      for (final target in ['fine', 'merged', 'unreadable']) {
        db.execute('delete from history where target = ?', [target]);
      }
      db.dispose();
      HistoryManager().updateCache();
    });

    test('folders that only differ in case are the same', () async {
      final manager = LocalFavoritesManager();
      manager
        ..createFolder('Art')
        ..addComic('Art', comic('mine'));
      HistoryManager().addHistory(entry('mine', 5));
      final data = await backup('case', now - 1);
      final other = await damage(
          data, 'local_favorite.db', favorites('art', 'theirs'));
      appdata.settings[45] = server.config;
      server.files['/${now - 1}.picadata'] = other;
      expect(await Webdav.downloadData(), isTrue);
      server.files['/$now.picadata'] =
          await damage(data, 'local_favorite.db', favorites('ART', 'theirs'));
      expect(await Webdav.downloadData(), isTrue);
      expect(await Webdav.downloadData(), isTrue);
      expect(manager.folderNames.where((n) => n.toLowerCase() == 'art'),
          ['Art']);
      expect(manager.getAllComics('Art').map((c) => c.target),
          unorderedEquals(['mine', 'theirs']));
      expect(HistoryManager().findSync('mine')!.page, 5);

      // The other device gets both too, and keeps its own name.
      appdata.settings[45] = '';
      final path = await exportDataToFile(false, '${root.path}/art.picadata');
      manager
        ..deleteFolder('Art')
        ..createFolder('art')
        ..addComic('art', comic('theirs'));
      await importBackup(path);
      await importBackup(path);
      expect(manager.folderNames.where((n) => n.toLowerCase() == 'art'),
          ['art']);
      expect(manager.getAllComics('art').map((c) => c.target),
          unorderedEquals(['mine', 'theirs']));
      expect(() => manager.createFolder('ART'), throwsException);
      expect(manager.createFolder('ART', true), 'ART0');
      manager
        ..deleteFolder('ART0')
        ..deleteFolder('art');
      HistoryManager()
        ..remove('mine')
        ..remove('case');
      ImageFavoriteManager.delete(
          const ImageFavorite('case', '', 'case', 1, 1, {}));
      appdata.favoriteTags.remove('case');
      final source = File('${root.path}/comic_source/case.js');
      if (source.existsSync()) source.deleteSync();
    });

    test('older backups are not merged silently, and not called merged',
        () async {
      final name = '${now - 200000}.picadata';
      server.files['/$name'] = await backup('years', now - 200000);
      server.files['/$now.picadata'] = await backup('today', now);
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(), isTrue);
      expect(has('today'), isTrue);
      expect(has('years'), isFalse);
      expect(server.requests, isNot(contains('GET /$name')));
      expect(syncProblem, contains('未合并'));
      expect(Webdav.state.deferred.keys, [name]);
      expect(Webdav.state.seen.keys, ['$now.picadata']);

      // It stays that way after a restart, and other devices are not told.
      Webdav.reset();
      expect(Webdav.state.deferred.keys, [name]);
      expect(await Webdav.uploadData(), isTrue);
      await settle();
      expect(puts(), hasLength(1));
      final upload = server.files.keys.last;
      late Map<String, dynamic> json;
      await repack(Uint8List.fromList(server.files[upload]!), (folder) {
        json = jsonDecode(File('${folder.path}/appdata').readAsStringSync());
      });
      expect(json['merged'].keys, contains('$now.picadata'));
      expect(json['merged'].keys, isNot(contains(name)));

      // Only when the user asks for it.
      expect(await Webdav.mergeOlder(), isTrue);
      expect(has('years'), isTrue);
      expect(Webdav.state.deferred, isEmpty);
      expect(Webdav.state.seen.keys, contains(name));
      expect(syncProblem, isNull);
      expect(server.files['/$name'], isNotNull);
      ['years', 'today'].forEach(remove);
    });

    test('a server that does not tell the size of files works', () async {
      server.sizes = false;
      server.files['/$now.picadata'] = await backup('unknown', now);
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(), isTrue);
      expect(syncProblem, isNull);
      expect(has('unknown'), isTrue);
      expect(await Webdav.uploadData(), isTrue);
      await settle();
      expect(puts(), hasLength(1));
      expect(server.files, hasLength(2));
      expect(server.files.keys, everyElement(endsWith('.picadata')));
      // Whether a file is complete is still checked.
      resetSync();
      appdata.settings[46] = '0';
      final data = server.files['/$now.picadata']!;
      server.files
        ..clear()
        ..['/$now.picadata'] = data.sublist(0, data.length ~/ 2);
      remove('unknown');
      expect(await Webdav.downloadData(), isFalse);
      expect(syncProblem, contains('已损坏'));
      expect(has('unknown'), isFalse);
    });

    test('damaged cookies change nothing, and trying again works', () async {
      setCookie('theirs');
      final good = await backup('cookies', now, theme: '4');
      setCookie('mine');
      final live = File('${root.path}/cookies.db');
      for (final broken in [otherDatabase(), List.filled(5000, 7)]) {
        final before = live.readAsBytesSync();
        server.files['/$now.picadata'] =
            await damage(good, 'cookies.db', broken);
        for (final config in [null, server.config]) {
          appdata.settings[45] = server.config;
          expect(await Webdav.downloadData(config), isFalse);
          expect(syncProblem, contains('已损坏'));
          expect(live.readAsBytesSync(), before);
          expect(cookie(), 'mine');
          expect(has('cookies'), isFalse);
          expect(appdata.settings[46], '0');
        }
        appdata.settings[45] = '';
      }
      server.files['/$now.picadata'] = good;
      expect(await Webdav.downloadData(server.config), isTrue);
      expect(cookie(), 'theirs');
      expect(has('cookies'), isTrue);
      setCookie('writable');
      expect(cookie(), 'writable');
      remove('cookies');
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

    test('first manual restore keeps 120-day-old history out of automatic sync',
        () async {
      const target = 'removed-from-newer';
      final previous = now - 120 * 86400;
      final old = '/$previous.picadata';
      final current = '/$now.picadata';
      final snapshot = await backup(target, previous);
      server.files[old] = await repack(snapshot, (folder) {
        final db = sqlite3.open('${folder.path}/history.db');
        db.execute('UPDATE history SET page = 5 WHERE target = ?', [target]);
        db.dispose();
      });
      // The new device has neither the old row nor a recent deletion marker.
      final local = sqlite3.open('${root.path}/history.db');
      local.execute('DELETE FROM read_removed WHERE target = ?', [target]);
      local.dispose();
      server.files[current] = await backup('latest', now);
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(server.config), isTrue);
      expect(hasHistory('latest'), isTrue);
      expect(hasHistory(target), isFalse);
      expect(await Webdav.downloadData(), isTrue);
      expect(HistoryManager().findSync(target)?.page, isNull);
      expect(Webdav.state.deferred.keys, [old.substring(1)]);
      expect(await Webdav.mergeOlder(), isTrue);
      expect(HistoryManager().findSync(target)?.page, 5);
      remove(target);
      remove('latest');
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
      // Far ahead, or an upload could get this name when the tests are slow.
      final foreign = await backup('late', now + 3600);
      appdata.settings[45] = server.config;
      server.onRequest = (request) {
        if (request.startsWith('MOVE')) {
          server.onRequest = null;
          server.files['/${now + 3600}.picadata'] = foreign;
        }
      };
      expect(await Webdav.uploadData(), isTrue);
      for (int i = 0; i < 20 && puts().length < 2; i++) {
        await settle();
      }
      await settle();
      expect(server.files['/${now + 3600}.picadata'], foreign);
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

      String record(String name) => jsonEncode({
            'comicSize': 1.0,
            'downloadedEps': [0],
            'chapters': null,
            'id': 'src-$name',
            'name': name,
            'subTitle': '',
            'tags': <String>[],
            'sourceKey': 'src',
            'sourceName': 'Source',
            'cover': '',
            'comicId': name,
          });

      void own(String name) {
        final db = sqlite3.open('${manager.path}/download.db');
        db.execute('insert into download values (?,?,?,?,?,?,?)',
            ['src-$name', name, '', 0, name, 1, record(name)]);
        db.dispose();
      }

      /// A backup with one downloaded comic, or without any.
      Future<String> withDownloads({bool empty = false}) async {
        final library = manager.path!;
        final other = createLibrary();
        manager.dispose();
        appdata.settings[22] = other.path;
        await manager.init();
        if (!empty) {
          own('new');
          for (int i = 0; i < 3; i++) {
            page('new/$i.png');
          }
        }
        final path = await exportDataToFile(true, '${root.path}/full.picadata');
        manager.dispose();
        appdata.settings[22] = library;
        await manager.init();
        return path;
      }

      /// The library in an unpacked backup.
      Directory library(Directory folder) => folder
          .listSync()
          .whereType<Directory>()
          .singleWhere((e) => !e.path.endsWith('comic_source'));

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
          expect(importMessage, isNull);
          expect(manager.isExists('src-new'), isTrue);
          expect(manager.isExists('src-old'), isFalse);
          expect(Directory('${manager.path}/old').existsSync(), isFalse);
          expect(private.existsSync(), isTrue);
          expect(
              Directory(manager.path!)
                  .listSync()
                  .where((e) => e.path.contains('.pica-')),
              isEmpty);
        });
      }

      Uint8List edited(Uint8List data, void Function(Database) run) =>
          Uint8List.fromList(database(run, data));

      for (final (name, reason, change) in <(
        String,
        String,
        void Function(Directory)
      )>[
        (
          'without an index',
          '没有下载索引',
          (dir) => File('${dir.path}/download.db').deleteSync()
        ),
        (
          'whose index is damaged',
          '索引无法打开',
          (dir) => File('${dir.path}/download.db')
              .writeAsBytesSync(List.filled(5000, 7))
        ),
        (
          'with a record that is not readable',
          '无法识别的下载记录: new',
          (dir) {
            final file = File('${dir.path}/download.db');
            file.writeAsBytesSync(edited(file.readAsBytesSync(),
                (db) => db.execute("update download set json = '{}'")));
          }
        ),
        (
          'with a missing page',
          '缺少图片: new (2)',
          (dir) => File('${dir.path}/new/1.png').deleteSync()
        ),
        (
          'with an empty page',
          '缺少图片: new (3)',
          (dir) => File('${dir.path}/new/2.png').writeAsBytesSync([])
        ),
        (
          'without the pages',
          '缺少图片: new',
          (dir) => Directory('${dir.path}/new').deleteSync(recursive: true)
        ),
      ]) {
        test('a library $name does not replace the downloads', () async {
          final data = File(await withDownloads()).readAsBytesSync();
          final file = File('${root.path}/unusable.picadata')
            ..writeAsBytesSync(
                await repack(data, (folder) => change(library(folder))));
          final old = page('old/0.png');
          own('old');
          FileSelectorPlatform.instance = _Picker(file.path);
          appdata.settings[46] = '7';
          expect(await importData(), isFalse);
          expect(importMessage, contains(reason));
          expect(importMessage, contains('当前的数据未改动'));
          expect(old.readAsBytesSync(), png);
          expect(manager.isExists('src-old'), isTrue);
          expect(manager.isExists('src-new'), isFalse);
          expect(Directory('${manager.path}/new').existsSync(), isFalse);
          expect(appdata.settings[46], '7');
        });
      }

      test('a library of an old version is still restored', () async {
        final data = File(await withDownloads()).readAsBytesSync();
        final file = File('${root.path}/legacy.picadata')
          ..writeAsBytesSync(await repack(data, (folder) {
            final dir = library(folder);
            File('${dir.path}/download.db').deleteSync();
            // One file for each comic, in a directory named after the id.
            Directory('${dir.path}/new').renameSync('${dir.path}/src-new');
            File('${dir.path}/src-new/info.json')
                .writeAsStringSync(record('new'));
          }));
        page('old/0.png');
        own('old');
        FileSelectorPlatform.instance = _Picker(file.path);
        expect(await importData(), isTrue, reason: importMessage);
        expect(manager.isExists('src-new'), isTrue);
        expect(manager.isExists('src-old'), isFalse);
        expect(manager.getImage('src-new', 0, 2).readAsBytesSync(), png);
      });

      test('a backup without comics keeps the downloads', () async {
        final path = await withDownloads(empty: true);
        final old = page('old/0.png');
        own('old');
        FileSelectorPlatform.instance = _Picker(path);
        expect(await importData(), isTrue);
        expect(importMessage, contains('已保留当前的下载内容'));
        expect(old.existsSync(), isTrue);
        expect(manager.isExists('src-old'), isTrue);
      });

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
          expect(manager.isExists('src-old'), isTrue);
          expect(File('${manager.path}/new/0.png').existsSync(), isFalse);
        }
      });

      test('a failure after replacing the downloads puts them back', () async {
        setCookie('theirs');
        final path = await withDownloads();
        setCookie('mine');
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
        expect(cookie(), 'mine');
        expect(old.existsSync(), isTrue);
        expect(manager.isExists('src-old'), isTrue);
        expect(manager.isExists('src-new'), isFalse);
        expect(Directory('${manager.path}/new').existsSync(), isFalse);
        expect(await importData(), isTrue);
        expect(cookie(), 'theirs');
        expect(manager.isExists('src-new'), isTrue);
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
