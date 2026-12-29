// A slow computer may take longer than the usual 30 seconds.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_loader/base_image_provider.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/image_favorites.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'sync_harness.dart';

/// The user picks [path], or cancels if there is none.
class _Picker extends FileSelectorPlatform {
  _Picker(this.path);

  final String? path;

  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async =>
      path == null ? null : XFile(path!);

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async =>
      path == null ? null : FileSaveLocation(path!);
}

/// The disk is full after a part of the file [path] was written, [failures]
/// times.
final class _FullDisk extends IOOverrides {
  _FullDisk(this.path, this.failures);

  final String path;
  int failures;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path == this.path ? _FullFile(file, this) : file;
  }
}

class _FullFile implements File {
  _FullFile(this.file, this.disk);

  final File file;
  final _FullDisk disk;

  @override
  String get path => file.path;

  @override
  Uri get uri => file.uri;

  @override
  bool existsSync() => file.existsSync();

  @override
  Future<File> copy(String newPath) => file.copy(newPath);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final opened = await file.open(mode: mode);
    if (mode == FileMode.read || disk.failures-- <= 0) return opened;
    await opened.writeFrom([1, 2, 3]);
    await opened.close();
    throw const FileSystemException('No space left on device');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

Map<String, dynamic> _gallery(String id, String pages) => {
      'title': 'book$id',
      'type': '',
      'time': '',
      'uploader': '',
      'subTitle': '',
      'stars': 1.0,
      'rating': '',
      'coverPath': '',
      'favorite': false,
      'link': 'https://e-hentai.org/g/$id/2/',
      'maxPage': pages,
      'auth': {'archiveDownload': 'unused'},
      'tags': <String, dynamic>{},
    };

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
    appdata.settings[8] = '';
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });

  tearDown(() async {
    await Webdav.idle;
    manager.downloading.clear();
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

  void insert(String id, String folder, Map<String, dynamic> json) {
    write('$folder/cover.jpg');
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)',
        [id, folder, '', 1700000000000, folder, 1.0, jsonEncode(json)]);
    db.dispose();
  }

  Map<String, dynamic> custom(String id, [List<int>? chapters]) => {
        'comicSize': 1.0,
        'downloadedEps': [for (final c in chapters ?? [1]) c - 1],
        'chapters': chapters == null
            ? null
            : {for (int i = 1; i <= 11; i++) 'c$i': 'Chapter $i'},
        'id': id,
        'name': id,
        'subTitle': '',
        'tags': <String>[],
        'sourceKey': 'src',
        'sourceName': 'Source',
        'cover': '',
        'comicId': id,
      };

  /// The records of a comic with five pages, by the folder.
  final records = {
    'ehentai': ('1', {'gallery': _gallery('1', '5'), 'size': 1.0}),
    'hitomi': (
      'hitomi2',
      {
        'comic': {
          'id': '2',
          'name': 'hitomi',
          'type': '',
          'artists': <String>[],
          'lang': '',
          'time': '',
          'files': [
            for (int i = 0; i < 5; i++)
              {
                'name': '$i',
                'hash': '$i',
                'hasWebp': true,
                'hasAvif': false,
                'height': 1,
                'width': 1,
                'galleryId': '2'
              }
          ],
        },
        'size': 1.0,
        'link': '',
        'cover': '',
      }
    ),
    'htmanga': (
      'Ht3',
      {
        'comic': {
          'id': '3',
          'coverPath': '',
          'name': 'htmanga',
          'category': '',
          'pages': 5,
          'tags': <String, String>{},
          'description': '',
          'uploader': '',
          'avatar': '',
          'uploadNum': 1,
        },
        'size': 1.0,
        'pageCount': 5,
      }
    ),
  };

  group('an archive with fewer pages than the gallery', skip: zipMissing, () {
    late HttpServer server;
    late Uint8List archive;

    void pack(int pages) {
      final file = File('${root.path}/archive.zip');
      if (file.existsSync()) file.deleteSync();
      final zip = ZipFile.open(file.path);
      for (int i = 0; i < pages; i++) {
        zip.addFileFromBytes('$i.png', Uint8List.fromList([...png, i]));
      }
      zip.close();
      archive = file.readAsBytesSync();
    }

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.contentLength = archive.length;
        } else {
          final range = RegExp(r'bytes=(\d+)-(\d+)')
              .firstMatch(request.headers.value('range')!)!;
          response.statusCode = 206;
          response.add(
              archive.sublist(int.parse(range[1]!), int.parse(range[2]!) + 1));
        }
        await response.close();
      });
    });
    tearDown(() => server.close(force: true));

    /// Whether the download finished, and its pages.
    Future<(bool, List<String>)> download(String pages) async {
      final folder = Directory('${manager.path}/book')..createSync();
      File('${folder.path}/cover.jpg').writeAsBytesSync(png);
      final result = Completer<bool>();
      final item = EhDownloadingItem.fromMap(
          {
            'gallery': _gallery('1', pages),
            'downloadType': 1,
            '_currentBytes': 0,
            '_totalBytes': 0,
            '_downloadLink': 'http://127.0.0.1:${server.port}/archive.zip',
            'id': '1',
            'type': 1,
            'directory': 'book',
            '_downloadedNum': 0,
            '_downloadingEp': 0,
            'index': 0,
            'links': null,
          },
          () => result.complete(true),
          () => result.complete(false),
          () async {},
          '1');
      manager.downloading
        ..clear()
        ..add(item);
      item.start();
      final finished = await result.future;
      return (
        finished,
        [
          for (final file in folder.listSync().whereType<File>())
            if (file.path.endsWith('.png')) file.uri.pathSegments.last
        ]..sort()
      );
    }

    test('is not finished, and is loaded again', () async {
      pack(4);
      var (finished, pages) = await download('5');
      expect(finished, isFalse);
      expect(pages, isEmpty);
      pack(5);
      (finished, pages) = await download('5');
      expect(finished, isTrue);
      expect(pages, ['0.png', '1.png', '2.png', '3.png', '4.png']);
    });

    test('is finished when nobody knows how many there are', () async {
      pack(4);
      final (finished, pages) = await download('');
      expect(finished, isTrue);
      expect(pages, hasLength(4));
    });
  });

  group('a backup without the last page of a comic', skip: zipMissing, () {
    late String backup;
    setUp(() => backup = '${root.path}/backup.picadata');
    tearDown(() => File(backup).deleteSync());

    Future<File> exportKnownBook() async {
      final (id, json) = records['htmanga']!;
      insert(id, 'htmanga', json);
      for (int i = 0; i < 5; i++) {
        write('htmanga/$i.png');
      }
      return File(await exportDataToFile(true, backup));
    }

    test('R19 a damaged PNG signature cannot replace a complete package', () async {
      final file = await exportKnownBook();
      final before = file.readAsBytesSync();
      write('htmanga/0.png', png.toList()..[0] ^= 1);
      await expectLater(exportDataToFile(true, backup),
          throwsA(isA<IncompleteLibrary>()));
      expect(file.readAsBytesSync(), before);
    });

    test('R19 manual import asks before taking a page with a damaged signature', () async {
      insert('src-other', 'other', custom('src-other'));
      write('other/0.png');
      final file = await exportKnownBook();
      file.writeAsBytesSync(await repackZip(root, file.readAsBytesSync(), (dir) {
        File('${dir.path}/download/htmanga/0.png')
            .writeAsBytesSync(png.toList()..[0] ^= 1);
      }));
      final folder = Directory('${manager.path}/htmanga');
      final before = snapshotDir(folder);
      FileSelectorPlatform.instance = _Picker(file.path);
      List<String>? asked;
      final imported = await importData(null, false, (names) async {
        asked = names;
        return false;
      });
      expect(asked, ['htmanga']);
      expect(imported, isFalse);
      expectDirBytesEqual(folder, before);
    });

    for (final MapEntry(key: name, value: (id, json)) in records.entries) {
      test('does not replace the whole one on this device: $name', () async {
        insert(id, name, json);
        for (int i = 0; i < 4; i++) {
          write('$name/$i.png');
        }
        insert('src-other', 'other', custom('src-other'));
        write('other/0.png');
        final last = write('$name/4.png');
        await exportDataToFile(true, backup);
        // Simulate an incomplete legacy backup without depending on a broken
        // exporter to produce one.
        final file = File(backup);
        file.writeAsBytesSync(await repackZip(root, file.readAsBytesSync(),
            (dir) => File('${dir.path}/download/$name/4.png').deleteSync()));
        final folder = Directory('${manager.path}/$name');
        final before = snapshotDir(folder);

        FileSelectorPlatform.instance = _Picker(backup);
        expect(await importData(), isFalse);
        expectDirBytesEqual(folder, before);
        expect(importMessage, contains('(5)'));

        // Asked like for every other comic that is not complete.
        List<String>? asked;
        expect(
            await importData(null, false, (names) async {
              asked = names;
              return true;
            }),
            isTrue);
        expect(asked, [name == 'ehentai' ? 'book1' : name]);
        expect(last.existsSync(), isTrue);
        expect(await manager.getComicLength(id), 5);
        expect(manager.isExists('src-other'), isTrue);

        // The other book has no known length. Keep the old path and
        // select the complete export that was actually published.
        final old = File(backup).readAsBytesSync();
        final complete = await exportDataToFile(true, backup);
        expect(complete, isNot(backup));
        expect(File(backup).readAsBytesSync(), old);
        addTearDown(File(complete).deleteSync);
        FileSelectorPlatform.instance = _Picker(complete);
        expect(
            await importData(
                null, false, (names) async => fail('asked for $names')),
            isTrue);
        expect(await manager.getComicLength(id), 5);
      });
    }

    test('is taken when nobody knows how many there are', () async {
      insert('1', 'book', {'gallery': _gallery('1', ''), 'size': 1.0});
      write('book/0.png');
      insert('src-other', 'other', custom('src-other'));
      write('other/0.png');
      await exportDataToFile(true, backup);
      FileSelectorPlatform.instance = _Picker(backup);
      expect(await importData(), isTrue, reason: importMessage);
      expect(await manager.getComicLength('1'), 1);
    });

    test('is taken when only the page of the comic names another number',
        () async {
      // Like all records of Htmanga from before the images were counted.
      final (id, json) = records['htmanga']!;
      insert(id, 'book', {...json}..remove('pageCount'));
      write('book/0.png');
      await exportDataToFile(true, backup);
      FileSelectorPlatform.instance = _Picker(backup);
      expect(await importData(), isTrue, reason: importMessage);
      expect(await manager.getComicLength(id), 1);
    });

    test('only registered leftovers are removed', () async {
      insert('src-book', 'book', custom('src-book'));
      write('book/0.png');
      await exportDataToFile(true, backup);
      final mine = write('.pica-del-notes/mine', [1, 2, 3]);
      final db = sqlite3.open('${manager.path}/download.db');
      write('.pica-del-1/0.png');
      db.execute('INSERT INTO pending_delete VALUES (?,?,?,?)',
          ['.pica-del-1', 'gone', 'src-gone', null]);
      db.dispose();
      FileSelectorPlatform.instance = _Picker(backup);
      expect(await importData(), isTrue, reason: importMessage);
      expect(mine.readAsBytesSync(), [1, 2, 3]);
      expect(Directory('${manager.path}/.pica-del-1').existsSync(), isFalse);
      expect(manager.isExists('src-book'), isTrue);
    });
  });

  group('exporting', skip: zipMissing, () {
    late File out;
    late List<int> before;

    setUp(() async {
      out = File('${root.path}/saved.picadata');
      FileSelectorPlatform.instance = _Picker(out.path);
      await exportDataToFile(false, out.path);
      before = out.readAsBytesSync();
      // The backup is a different one now.
      appdata.favoriteTags = {'a new tag'};
    });
    tearDown(() {
      appdata.favoriteTags = {};
      final part = Directory('${out.path}.part');
      if (part.existsSync()) part.deleteSync();
      if (out.existsSync()) out.deleteSync();
      expect(Directory('${App.cachePath}/export_staging').listSync(), isEmpty);
    });

    /// Only the chosen file can be written, not its folder.
    void lockFolder() => Directory('${out.path}.part').createSync();

    Future<void> expectNewBackup() async {
      final folder = root.createTempSync('unpacked-');
      addTearDown(() => folder.deleteSync(recursive: true));
      await unpackZip(out.path, folder.path);
      expect(File('${folder.path}/appdata').readAsStringSync(),
          contains('a new tag'));
    }

    for (final locked in [false, true]) {
      final where = locked ? 'only its file can be written' : 'it is replaced';

      test('a failure keeps the old backup when $where', () async {
        if (locked) lockFolder();
        final sources = Directory('${root.path}/comic_source');
        final source = File('${sources.path}/src.js')..writeAsStringSync('a');
        addTearDown(source.deleteSync);
        // It can not be read.
        final reading = source.openSync(mode: FileMode.append)
          ..lockSync(FileLock.blockingExclusive);
        try {
          expect(await runExportData(false), isFalse);
        } finally {
          reading.closeSync();
        }
        expect(out.readAsBytesSync(), before);
      }, skip: !Platform.isWindows);

      testWidgets('the new backup is there when $where', (tester) async {
        await tester.runAsync(() async {
          if (locked) lockFolder();
          await exportDataToFile(false, out.path);
          expect(out.readAsBytesSync(), isNot(before));
          await expectNewBackup();
        });
      });
    }

    test('the old backup is put back when the disk is full', () async {
      lockFolder();
      final disk = _FullDisk(out.path, 1);
      await IOOverrides.runWithIOOverrides(
          () => expectLater(
              exportDataToFile(false, out.path), throwsA(anything)),
          disk);
      expect(disk.failures, lessThanOrEqualTo(0));
      expect(out.readAsBytesSync(), before);
    });

    test('the old backup is not lost when it can not be put back', () async {
      lockFolder();
      Object? error;
      await IOOverrides.runWithIOOverrides(
          () => exportDataToFile(false, out.path)
              .then<void>((_) {}, onError: (Object e) => error = e),
          _FullDisk(out.path, 2));
      final kept = File('${root.path}/saved.picadata.bak');
      addTearDown(kept.deleteSync);
      expect('$error', contains('saved.picadata.bak'));
      expect(kept.readAsBytesSync(), before);
    });

    test('a chapter that is deleted meanwhile is not missing in the backup',
        () async {
      insert('src-book', 'book', custom('src-book', [1, 2]));
      write('book/1/0.png');
      write('book/2/0.png');
      final initial = await exportDataToFile(true, out.path);
      before = File(initial).readAsBytesSync();
      // Packed first, so that the chapter is deleted before the pages are.
      final source = File('${root.path}/comic_source/large.data')
        ..writeAsBytesSync([
          for (int i = 0; i < 4 << 20; i++) (i * 73 + (i >> 8)) & 0xff
        ]);
      addTearDown(source.deleteSync);
      var failed = false;
      String? saved;
      final export = exportDataToFile(true, initial).then<void>((path) {
        saved = path;
      }, onError: (_) {
        failed = true;
      });
      expect(
          await manager.deleteEpisode(
              (await manager.getComicOrNull('src-book'))!, 1),
          isNull);
      await export;
      expect(File(initial).readAsBytesSync(), before);
      if (!failed) {
        expect(saved, isNot(initial));
        // The disk was slow, the pages were packed before they were deleted.
        final folder = root.createTempSync('unpacked-');
        addTearDown(() => folder.deleteSync(recursive: true));
        await unpackZip(saved!, folder.path);
        for (final ep in [1, 2]) {
          expect(File('${folder.path}/download/book/$ep/0.png').existsSync(),
              isTrue);
        }
      }
      // It works again, without what is gone.
      final after = await exportDataToFile(true, initial);
      expect(File(initial).readAsBytesSync(), before);
      expect(File(after).readAsBytesSync(), isNot(before));
    });

    test('nothing is left of a new file when the disk is full', () async {
      out.deleteSync();
      lockFolder();
      await IOOverrides.runWithIOOverrides(
          () => expectLater(
              exportDataToFile(false, out.path), throwsA(anything)),
          _FullDisk(out.path, 1));
      expect(out.existsSync(), isFalse);
    });

    testWidgets('nothing is reported when the user cancels', (tester) async {
      FileSelectorPlatform.instance = _Picker(null);
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          home: Builder(
              builder: (context) => TextButton(
                  onPressed: () => exportDataSetting(context),
                  child: const Text('open')))));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('导出不含下载的数据'));
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('成功导出'), findsNothing);
      expect(find.text('导出失败'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(out.readAsBytesSync(), before);
    });
  });

  group('pages of different comics are not mixed up', () {
    Future<void> expectPages(String id, String folder, int ep) async {
      for (int i = 0; i < 12; i++) {
        final file = await manager.getImageAsync(id, ep, i);
        expect(file.readAsBytesSync(), [...png, ...utf8.encode('$folder/$i')],
            reason: '$id $ep $i');
      }
    }

    void writePages(String folder) {
      for (int i = 0; i < 12; i++) {
        write('$folder/$i.png', [...png, ...utf8.encode('$folder/$i')]);
      }
    }

    test('chapter 1 and 11 of one', () async {
      insert('src-book', 'book', custom('src-book', [1, 11]));
      writePages('book/1');
      writePages('book/11');
      for (final ep in [1, 11, 1]) {
        await expectPages('src-book', 'book/$ep', ep);
      }
    });

    test('two whose ids and chapters read the same', () async {
      for (final id in ['src-1', 'src-11']) {
        insert(id, id, custom(id, [1]));
        writePages('$id/1');
      }
      for (final id in ['src-1', 'src-11', 'src-1']) {
        await expectPages(id, '$id/1', 1);
      }
    });

    testWidgets('favorite images', (tester) async {
      final images = [
        for (final (id, ep, page) in [
          ('src-1', 1, 10),
          ('src-1', 11, 0),
          ('src-11', 1, 0),
          ('src-11', 10, 1),
        ])
          ImageFavorite(id, '', '$id/$ep/$page', ep, page, {'url': ''})
      ];
      final keys = <String>{};
      for (final image in images) {
        await tester.pumpWidget(
            MaterialApp(home: FavoriteImageTile(image)));
        final shown = tester.widget<Image>(find.byType(Image)).image;
        keys.add((shown as BaseImageProvider).key);
      }
      expect(keys, hasLength(images.length));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(minutes: 1));
    });
  });
}
