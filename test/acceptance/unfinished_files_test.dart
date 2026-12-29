// A slow computer may take longer than the usual 30 seconds.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'sync_harness.dart';

class _Item extends DownloadingItem {
  _Item(String id, {this.cover = '', this.image})
      : super.fromMap({
          'id': id,
          'type': DownloadType.htmanga.index,
          'directory': id,
          '_downloadedNum': 0,
          '_downloadingEp': 0,
          'index': 0,
          'links': {
            '0': ['a', 'b']
          },
        }, null, null, null);

  @override
  final String cover;

  /// Called when an image is about to be saved.
  final void Function()? image;

  @override
  Future<void> downloadCover() async {
    if (cover.isNotEmpty) await super.downloadCover();
  }

  @override
  Stream<DownloadProgress> downloadImage(String link) async* {
    image?.call();
    // Large enough for the writing to take a moment.
    yield DownloadProgress(
        1, 1, link, '', Uint8List.fromList([...png, ...Uint8List(8 << 20)]));
  }

  @override
  String get title => id;

  @override
  Map<String, dynamic> toMap() => toBaseMap()
    ..['comic'] = HtComicInfo(id, '', id, 'cat', 2, const {}, '', 'u', '', 0,
            const [])
        .toJson();

  @override
  Future<Map<int, List<String>>> getLinks() => throw UnimplementedError();

  @override
  DownloadedItem toDownloadedItem() => throw UnimplementedError();
}

/// Outside of [main], whose variables can not be sent to an isolate.
Future<void> _unpackZip(String zip, String folder) =>
    Isolate.run(() => ZipFile.openAndExtract(zip, folder));

/// Files that are listed, read or deleted while the app still writes them.
void main() {
  late Directory root;
  final manager = DownloadManager();

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
    SingleInstanceCookieJar('${root.path}/cookies.db');
    Directory('${root.path}/comic_source').createSync(recursive: true);
    appdata.settings[82] = '000000000000';
    try {
      await JsEngine().init();
    } catch (_) {}
    await HistoryManager().init();
    await LocalFavoritesManager().init();
  });

  setUp(() async {
    resetSync();
    appdata.settings[45] = '';
    appdata.settings[46] = '0';
    appdata.blockingKeyword = [];
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });

  tearDown(() async {
    appdata.settings[45] = '';
    await Webdav.idle;
    manager.dispose();
    await deleteLibraries();
  });

  tearDownAll(() {
    SingleInstanceCookieJar.instance?.dispose();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // The databases of the app stay open.
    }
  });

  File write(String name, [List<int>? data]) =>
      File('${manager.path}/$name')
        ..createSync(recursive: true)
        ..writeAsBytesSync(data ?? png);

  void insertComic(String name) {
    write('$name/cover.jpg');
    write('$name/0.png');
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)', [
      'src-$name',
      name,
      '',
      1700000000000,
      name,
      1.0,
      jsonEncode({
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
      }),
    ]);
    db.dispose();
  }

  /// The names in the zip, and the folder it was unpacked to.
  Future<(Set<String>, Directory)> unpack(String zip) async {
    final folder = root.createTempSync('unpacked-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final to = folder.path;
    await _unpackZip(zip, to);
    return (
      {
        for (final file in folder.listSync(recursive: true).whereType<File>())
          file.path.substring(to.length + 1).replaceAll('\\', '/')
      },
      folder
    );
  }

  group('backups', skip: zipMissing, () {
    late String out;
    setUp(() => out = '${root.path}/backup.picadata');
    tearDown(() {
      if (File(out).existsSync()) File(out).deleteSync();
    });

    test('there is nothing unfinished in a backup', () async {
      insertComic('book');
      manager.downloading.add(_Item('running'));
      write('running/0.png');
      for (final name in [
        'newDownload.json.tmp',
        'running/.1-123.part',
        'running/cover.jpg.tmp',
        'running/temp.zip',
        'running/temp.zip.part',
        'running/temp.zip.download',
        'running/temp.zip.download.tmp',
        'running/.archive/1.png',
        '.pica-hd-work/abc.part',
      ]) {
        write(name, [1, 2, 3]);
      }
      File('${root.path}/comic_source/src.data.tmp').writeAsStringSync('{"a');
      addTearDown(
          () => File('${root.path}/comic_source/src.data.tmp').deleteSync());

      await exportDataToFile(true, out);
      final (names, folder) = await unpack(out);
      final library = names.where((n) => n.startsWith('download/'));
      expect(library.map((n) => n.substring(9)), {
        'download.db',
        'newDownload.json',
        'book/cover.jpg',
        'book/0.png',
        'running/0.png',
      });
      expect(names.where((n) => n.contains('.tmp')), isEmpty);
      // The queue as it is now, although it was not saved yet.
      final queue = jsonDecode(
          File('${folder.path}/download/newDownload.json').readAsStringSync());
      expect(queue['downloading'].single['id'], 'running');
    });

    test('a backup can be made while a download goes on', () async {
      insertComic('book');
      manager.downloading.add(_Item('running'));
      for (int i = 0; i < 200; i++) {
        write('running/$i.png', [...png, ...List.filled(20000, i)]);
      }
      final saved = <String>{};
      addTearDown(() {
        for (final name in saved) {
          if (File(name).existsSync()) File(name).deleteSync();
        }
      });
      for (int round = 0; round < 3; round++) {
        var done = false;
        final export = exportDataToFile(true, out)
            .whenComplete(() => done = true);
        // Everything that a download does with its files, all the time.
        for (int i = 0; !done; i++) {
          final part = write('running/.$i-1.part');
          final page = write('running/${i % 200}.jpg');
          await Future.delayed(Duration.zero);
          part.renameSync('${manager.path}/running/n$round-$i.png');
          manager.cancel('unknown'); // saves the queue
          // Not possible while it is copied, a download tries it once.
          try {
            page.deleteSync();
          } on FileSystemException {
            page.path;
          }
        }
        final path = await export;
        if (round == 0) expect(path, out);
        expect(saved.add(path), isTrue);
        expect(saved.every((name) => File(name).existsSync()), isTrue);
      }
      final (names, _) = await unpack(saved.last);
      expect(names, containsAll(['download/book/0.png', 'appdata']));
    });

    test('a failed export keeps the previous backup', () async {
      insertComic('book');
      final source = File('${root.path}/comic_source/src.js')
        ..writeAsStringSync('class');
      addTearDown(source.deleteSync);
      final reading = source.openSync(mode: FileMode.append);
      reading.lockSync(FileLock.blockingExclusive);
      File(out).writeAsStringSync('the previous backup');
      try {
        await expectLater(exportDataToFile(true, out), throwsA(anything));
      } finally {
        reading.closeSync();
      }
      // The previous backup is only replaced by a complete one.
      expect(File(out).readAsStringSync(), 'the previous backup');
      expect(File('$out.part').existsSync(), isFalse);
      final saved = await exportDataToFile(true, out);
      expect(saved, isNot(out));
      expect(File(out).readAsStringSync(), 'the previous backup');
      expect((await unpack(saved)).$1, contains('download/book/0.png'));
    }, skip: !Platform.isWindows);

    test('nothing stays behind after an export', () async {
      await Future.wait([
        exportDataToFile(true, out),
        exportDataToFile(false, '$out.2'),
      ]);
      expect((await unpack(out)).$1, contains('download/download.db'));
      expect((await unpack('$out.2')).$1, contains('appdata'));
      File('$out.2').deleteSync();
      expect(Directory('${App.cachePath}/export_staging').listSync(), isEmpty);
    });

    test('exported comics have no unfinished files', () async {
      write('book/1/0.png');
      write('book/2/.0-1.part', [1]);
      write('book/temp.zip', [1]);
      final data =
          ExportComicData('id', manager.path!, 'book', ['one', 'two'], 'book');
      expect(await runningExportComic(data), isTrue);
      final (names, _) = await unpack('${manager.path}/book.zip');
      expect(names, {'book/one/0.png'});
      // Nothing that looks like a complete one is left after a failure.
      write('book/not a chapter/0.png');
      expect(await runningExportComics([data]), isFalse);
      expect(File('${manager.path}/comics.zip').existsSync(), isFalse);
    });
  });

  group('app data', () {
    File settings() => File('${root.path}/settings');

    test('settings are saved when the call returns', () async {
      appdata.settings[1] = 'first';
      final saving = appdata.updateSettings(false);
      expect(jsonDecode(settings().readAsStringSync())[1], 'first');
      // The new download folder is not lost to an earlier change.
      final path = appdata.settings[22];
      appdata.saveDownloadPath('new folder');
      await saving;
      expect(jsonDecode(settings().readAsStringSync())[22], 'new folder');
      appdata.saveDownloadPath(path);
      appdata.settings[1] = 'dd';
    });

    test('the login of a source is saved when the call returns', () {
      final file = File('${root.path}/comic_source/picacg.data');
      addTearDown(() {
        picacg.data.remove('test');
        file.deleteSync();
      });
      for (final value in ['1', '2']) {
        picacg.data['test'] = value;
        picacg.saveData();
        expect(jsonDecode(file.readAsStringSync())['test'], value);
      }
    });

    test('nothing comes back after all data was cleared', () async {
      final path = appdata.settings[22];
      appdata.settings[1] = 'old';
      appdata.blockingKeyword = ['old'];
      appdata.searchHistory = ['old'];
      // Like the settings page, which does not wait either.
      for (int i = 0; i < 20; i++) {
        unawaited(appdata.updateSettings());
      }
      unawaited(appdata.writeData());
      unawaited(appdata.writeHistory());
      await clearAppdata();
      expect(appdata.settings[1], isNot('old'));
      expect(settings().existsSync(), isFalse);
      final saved = await SharedPreferences.getInstance();
      expect(saved.getStringList('blockingKeyword') ?? [], isEmpty);
      expect(saved.getStringList('search') ?? [], isEmpty);
      appdata.settings[22] = path;
      appdata.settings[50] = 'cn';
      appdata.settings[82] = '000000000000';
    });

    test('a running sync does not upload the cleared data', () async {
      final server = ExtendedFakeWebdav();
      await server.start();
      addTearDown(server.stop);
      final path = appdata.settings[22];
      final exporter = Webdav.exporter;
      addTearDown(() => Webdav.exporter = exporter);
      final started = Completer<void>(), go = Completer<void>();
      final exported = <String>[];
      Webdav.exporter = (version) async {
        started.complete();
        await go.future;
        exported.add(appdata.settings[1]);
        return (File('${root.path}/export')..writeAsBytesSync(emptyZip)).path;
      };
      appdata.settings[1] = 'mine';
      appdata.settings[45] = server.config;
      final upload = Webdav.uploadData();
      await started.future;
      var cleared = false;
      final clearing = clearAppdata().then((_) => cleared = true);
      // Without a sync this is more than enough.
      await Future.delayed(const Duration(seconds: 1));
      expect(cleared, isFalse);
      go.complete();
      expect(await upload, isTrue);
      await clearing;
      expect(exported, ['mine']);
      expect(settings().existsSync(), isFalse);
      expect(Webdav.state.pending, isFalse);
      appdata.settings[22] = path;
      appdata.settings[50] = 'cn';
      appdata.settings[82] = '000000000000';
    });
  });

  group('downloads', () {
    test('the queue is still saved when the library is closed', () async {
      manager.downloading.add(_Item('a'));
      manager.downloading.add(_Item('b'));
      manager.downloading.add(_Item('c'));
      manager.cancel('b');
      manager.cancel('c');
      final file = File('${manager.path}/newDownload.json');
      manager.dispose();
      expect(manager.downloading, isEmpty);
      await manager.idle;
      final queue = jsonDecode(file.readAsStringSync())['downloading'] as List;
      expect(queue.map((e) => e['id']), ['a']);
    });

    test('nothing is left of a download that is canceled while it saves',
        () async {
      // At different moments: before, while and after the pages are written.
      for (int round = 0; round < 12; round++) {
        final folder = Directory('${manager.path}/book$round');
        final loaded = Completer<void>();
        final item = _Item('book$round', image: () {
          if (!loaded.isCompleted) loaded.complete();
        });
        manager.downloading.add(item);
        manager.start();
        await loaded.future;
        await Future.delayed(Duration(milliseconds: round * 2));
        manager.cancel(item.id);
        await manager.idle;
        expect(folder.existsSync(), isFalse);
      }
    });

    test('R13 a slow but progressing cover still reaches disk', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        response.contentLength = png.length;
        response.add(png.take(10).toList());
        await response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 11300));
        response.add(png.skip(10).toList());
        await response.close();
      });
      final item = _Item('slow', cover: 'http://127.0.0.1:${server.port}/cover');
      await item.downloadCover();
      expect(File('${item.path}/cover.jpg').readAsBytesSync(), png);
    });

    test('a disconnected cover server does not abort the download', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
      });
      final item = _Item('book', cover: 'http://127.0.0.1:${server.port}/cover');
      await item.downloadCover();
      expect(File('${item.path}/cover.jpg').existsSync(), isFalse);
    });

    test('a late cover does not bring a canceled download back', () async {
      final requested = Completer<void>(), send = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final sent = Completer<void>();
      server.listen((request) async {
        requested.complete();
        await send.future;
        request.response.add(png);
        await request.response.close();
        sent.complete();
      });
      final item =
          _Item('book', cover: 'http://127.0.0.1:${server.port}/cover.jpg');
      final folder = Directory('${manager.path}/book')..createSync();
      manager.downloading.add(item);
      final cover = item.downloadCover();
      await requested.future;
      manager.cancel('book');
      await manager.idle;
      expect(folder.existsSync(), isFalse);
      send.complete();
      await sent.future;
      await cover;
      expect(folder.existsSync(), isFalse);
    });
  });
}
