// Variant audit tests for download, backup, sync, data clearing, and path moves.
// Each must-fix bug pairs a normal baseline (passes) with a regression test
// (currently fails on the audited commit).
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/library/fingerprint.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/picacg_network/models.dart';
import 'package:pica_comic/network/picacg_network/picacg_download_model.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/image_check.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_harness.dart';

/// A valid 2x2 non-uniform PNG that passes both [isWholeImage] and
/// [fingerprint] (width > 0, height > 0, decodable).
final Uint8List _validPngA = Uint8List.fromList([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
  0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
  0xde, 0x00, 0x00, 0x00, 0x0c, 0x49, 0x44, 0x41,
  0x54, 0x08, 0xd7, 0x63, 0xf8, 0xcf, 0xc0, 0x00,
  0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xdd, 0x8d,
  0xb0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e,
  0x44, 0xae, 0x42, 0x60, 0x82,
]);

void _insertPicacgComic(
  String dbPath, {
  required String id,
  required String title,
  required String directory,
  required List<String> chapters,
  required List<int> downloadedChapters,
}) {
  final db = sqlite3.open(dbPath);
  try {
    final comicItem = ComicItem(
      Profile('u', '', '', 0, 0, 'author', '', false, '', ''),
      title,
      '',
      '',
      'author',
      '',
      [],
      [],
      0,
      0,
      false,
      false,
      chapters.length,
      id,
      1,
      '',
      chapters,
      [],
    );
    final item = DownloadedComic(comicItem, chapters, 1.0, downloadedChapters);
    db.execute(
      'INSERT OR REPLACE INTO download VALUES (?,?,?,?,?,?,?)',
      [
        id,
        title,
        'author',
        DateTime(2025, 1, 1).millisecondsSinceEpoch,
        directory,
        1.0,
        jsonEncode(item.toJson()),
      ],
    );
  } finally {
    db.dispose();
  }
}

class _CoverTestDownloadItem extends DownloadingHtComic {
  _CoverTestDownloadItem(
    HtComicInfo comic,
    this.coverUrl,
    DownloadProgressCallback whenFinish,
    DownloadProgressCallback whenError,
    DownloadProgressCallbackAsync updateInfo,
  ) : super(comic, whenFinish, whenError, updateInfo, 'Ht${comic.id}');

  final String coverUrl;

  @override
  String get cover => coverUrl;

  @override
  Future<Map<int, List<String>>> getLinks() async => {
        0: ['http://local/0.png'],
      };

  @override
  Stream<DownloadProgress> downloadImage(String link) async* {
    yield DownloadProgress(1, 1, link, '', Uint8List.fromList(_validPngA));
  }
}

final class _LockDeleteDirOverrides extends IOOverrides {
  _LockDeleteDirOverrides(this.lockedDirPath);

  final String lockedDirPath;

  String _norm(String p) => p.replaceAll('\\', '/');

  @override
  Directory createDirectory(String path) {
    final dir = super.createDirectory(path);
    if (_norm(path) == _norm(lockedDirPath)) {
      return _LockedDeleteDirectory(dir);
    }
    return dir;
  }
}

class _LockedDeleteDirectory implements Directory {
  _LockedDeleteDirectory(this._inner);

  final Directory _inner;

  @override
  String get path => _inner.path;

  @override
  Uri get uri => _inner.uri;

  @override
  bool existsSync() => _inner.existsSync();

  @override
  void deleteSync({bool recursive = false}) {
    throw FileSystemException('Directory is in use', path);
  }

  @override
  void createSync({bool recursive = false}) =>
      _inner.createSync(recursive: recursive);

  @override
  Directory renameSync(String newPath) => _inner.renameSync(newPath);

  @override
  List<FileSystemEntity> listSync(
          {bool recursive = false, bool followLinks = true}) =>
      _inner.listSync(recursive: recursive, followLinks: followLinks);

  @override
  Directory get parent => _inner.parent;

  @override
  Directory get absolute => _inner.absolute;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

class _StallablePicacgDownload extends PicDownloadingItem {
  _StallablePicacgDownload(
    ComicItem comic,
    List<int> downloadEps,
    this.imageStarted,
    this.releaseImage,
    DownloadProgressCallback whenFinish,
    DownloadProgressCallback whenError,
    DownloadProgressCallbackAsync updateInfo,
  ) : super(comic, downloadEps, whenFinish, whenError, updateInfo, comic.id);

  final Completer<void> imageStarted;
  final Completer<void> releaseImage;

  @override
  Future<Map<int, List<String>>> getLinks() async => {
        2: ['http://local/ep2-0.png'],
      };

  @override
  Future<void> downloadCover() async {}

  @override
  Stream<DownloadProgress> downloadImage(String link) async* {
    if (!imageStarted.isCompleted) imageStarted.complete();
    await releaseImage.future;
    yield DownloadProgress(1, 1, link, '', Uint8List.fromList(_validPngA));
  }
}

class _SaveLocationPicker extends FileSelectorPlatform {
  _SaveLocationPicker(this.savePath);

  final String? savePath;

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async =>
      savePath == null ? null : FileSaveLocation(savePath!);
}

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

  group('Category 1: incomplete data treated as complete', () {
    late Directory libDir;

    setUp(() async {
      manager.dispose();
      await manager.idle;
      libDir = root.createTempSync('cat1-lib-');
      appdata.settings[22] = libDir.path;
      await manager.init();
    });

    tearDown(() async {
      manager.dispose();
      await manager.idle;
      if (libDir.existsSync()) libDir.deleteSync(recursive: true);
    });

    test('baseline: library dedup accepts two complete identical comics and moves one to recycle bin', () {
      Directory('${libDir.path}/bookA/1').createSync(recursive: true);
      File('${libDir.path}/bookA/1/0.png').writeAsBytesSync(_validPngA);
      Directory('${libDir.path}/bookB/1').createSync(recursive: true);
      File('${libDir.path}/bookB/1/0.png').writeAsBytesSync(_validPngA);

      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'bookA',
        title: 'Book A',
        directory: 'bookA',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'bookB',
        title: 'Book B',
        directory: 'bookB',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      final books = manager.libraryBooks().toList();
      final volA = scanVolume(libDir.path, books.firstWhere((b) => b.id == 'bookA'), null);
      final volB = scanVolume(libDir.path, books.firstWhere((b) => b.id == 'bookB'), null);
      expect(volA.complete, isTrue);
      expect(volB.complete, isTrue);
      expect(compare(volA, volB).identical, isTrue);

      manager.recycleBin.move(volA, volB);
      expect(manager.isExists('bookA'), isTrue);
      expect(manager.isExists('bookB'), isFalse);
      expect(manager.recycleBin.entries.length, 1);
    });

    test('empty chapter folder in library comic must not be treated as complete or identical for recycling', () {
      // bookA has chapter 1 with 0.png AND an empty chapter 2 folder (missing all pages of ep 2).
      Directory('${libDir.path}/bookA/1').createSync(recursive: true);
      File('${libDir.path}/bookA/1/0.png').writeAsBytesSync(_validPngA);
      Directory('${libDir.path}/bookA/2').createSync(recursive: true);

      // bookB is a complete single-chapter copy with the same page in chapter 1.
      Directory('${libDir.path}/bookB/1').createSync(recursive: true);
      File('${libDir.path}/bookB/1/0.png').writeAsBytesSync(_validPngA);

      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'bookA',
        title: 'Book A',
        directory: 'bookA',
        chapters: ['Ep 1', 'Ep 2'],
        downloadedChapters: [0, 1],
      );
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'bookB',
        title: 'Book B',
        directory: 'bookB',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      final books = manager.libraryBooks().toList();
      final volA = scanVolume(libDir.path, books.firstWhere((b) => b.id == 'bookA'), null);
      final volB = scanVolume(libDir.path, books.firstWhere((b) => b.id == 'bookB'), null);

      // An empty chapter directory means bookA is incomplete/corrupted and must
      // never be treated as complete or allowed to recycle bookB.
      expect(volA.complete, isFalse);
      expect(compare(volA, volB).identical, isFalse);
      expect(() => manager.recycleBin.move(volA, volB), throwsStateError);
    });

    test('baseline: checkLibrary accepts complete multi-chapter comic with blank chapter title', () async {
      final staged = root.createTempSync('cat1-staged-ok-');
      addTearDown(() {
        if (staged.existsSync()) staged.deleteSync(recursive: true);
      });
      final db = sqlite3.open('${staged.path}/download.db');
      db.execute('''
        CREATE TABLE download (
          id text primary key, title text, subtitle text,
          time int, directory text, size int, json text
        )
      ''');
      db.dispose();
      _insertPicacgComic(
        '${staged.path}/download.db',
        id: 'comicBlank',
        title: 'Comic Blank Ep',
        directory: 'comicBlank',
        chapters: ['Ep 1', '', 'Ep 3'],
        downloadedChapters: [0, 2],
      );
      Directory('${staged.path}/comicBlank/1').createSync(recursive: true);
      File('${staged.path}/comicBlank/1/0.png').writeAsBytesSync(_validPngA);
      Directory('${staged.path}/comicBlank/3').createSync(recursive: true);
      File('${staged.path}/comicBlank/3/0.png').writeAsBytesSync(_validPngA);

      expect(await DownloadManager.checkLibrary(staged), isTrue);
    });

    test('checkLibrary must reject missing chapter directory even when blank chapter titles shrink eps.length', () async {
      final staged = root.createTempSync('cat1-staged-miss-');
      addTearDown(() {
        if (staged.existsSync()) staged.deleteSync(recursive: true);
      });
      final db = sqlite3.open('${staged.path}/download.db');
      db.execute('''
        CREATE TABLE download (
          id text primary key, title text, subtitle text,
          time int, directory text, size int, json text
        )
      ''');
      db.dispose();
      // DownloadedComic.eps filters blank titles via getNoBlankList(), so
      // ['Ep 1', '', 'Ep 3'] has eps.length == 2 while chapter index 2 (folder '3')
      // is recorded in downloadedChapters.
      _insertPicacgComic(
        '${staged.path}/download.db',
        id: 'comicBlank',
        title: 'Comic Blank Ep',
        directory: 'comicBlank',
        chapters: ['Ep 1', '', 'Ep 3'],
        downloadedChapters: [0, 2],
      );
      Directory('${staged.path}/comicBlank/1').createSync(recursive: true);
      File('${staged.path}/comicBlank/1/0.png').writeAsBytesSync(_validPngA);
      // Chapter 3 directory is completely missing from the backup.

      await expectLater(
        DownloadManager.checkLibrary(staged),
        throwsA(isA<IncompleteLibrary>()),
      );
    });

    test('baseline: downloadCover fetches and saves valid cover when missing', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.statusCode = 200;
        req.response.add(_validPngA);
        await req.response.close();
      });

      final done = Completer<bool>();
      final info = HtComicInfo('101', 'http://127.0.0.1:${server.port}/cover.png',
          'CoverOk', 'cat', 1, const {}, '', 'u', '', 0, const []);
      final item = _CoverTestDownloadItem(
        info,
        'http://127.0.0.1:${server.port}/cover.png',
        () {
          if (!done.isCompleted) done.complete(true);
        },
        () {
          if (!done.isCompleted) done.complete(false);
        },
        () async {},
      );
      manager.downloading.addLast(item);
      item.start();
      expect(await done.future.timeout(const Duration(seconds: 10)), isTrue);
      final cover = File('${item.path}/cover.jpg');
      expect(cover.existsSync(), isTrue);
      expect(isWholeImage(cover.readAsBytesSync()), isTrue);
      manager.downloading.clear();
    });

    test('downloadCover must not skip a 0-byte or truncated cover.jpg on resume and mark download complete', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var coverRequests = 0;
      server.listen((req) async {
        coverRequests++;
        req.response.statusCode = 200;
        req.response.add(_validPngA);
        await req.response.close();
      });

      final done = Completer<bool>();
      final info = HtComicInfo('102', 'http://127.0.0.1:${server.port}/cover.png',
          'CoverZero', 'cat', 1, const {}, '', 'u', '', 0, const []);
      final item = _CoverTestDownloadItem(
        info,
        'http://127.0.0.1:${server.port}/cover.png',
        () {
          if (!done.isCompleted) done.complete(true);
        },
        () {
          if (!done.isCompleted) done.complete(false);
        },
        () async {},
      )..directory = 'CoverZero';

      // Simulate an existing 0-byte cover left on disk before resume.
      Directory('${libDir.path}/CoverZero').createSync(recursive: true);
      File('${libDir.path}/CoverZero/cover.jpg').writeAsBytesSync(const []);

      manager.downloading.addLast(item);
      item.start();
      expect(await done.future.timeout(const Duration(seconds: 10)), isTrue);
      final cover = File('${item.path}/cover.jpg');
      expect(coverRequests, greaterThan(0),
          reason: '0-byte cover must be re-downloaded rather than skipped');
      expect(cover.lengthSync(), greaterThan(0));
      expect(isWholeImage(cover.readAsBytesSync()), isTrue);
      manager.downloading.clear();
    });

    test('baseline: runningExportComic exports a complete comic to zip', () async {
      Directory('${libDir.path}/expOk/1').createSync(recursive: true);
      File('${libDir.path}/expOk/1/0.png').writeAsBytesSync(_validPngA);
      File('${libDir.path}/expOk/cover.jpg').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'expOk',
        title: 'ExpOk',
        directory: 'expOk',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      final ok = await runningExportComic(
        ExportComicData('expOk', libDir.path, 'ExpOk', ['Ep 1'], 'expOk'),
      );
      expect(ok, isTrue);
      expect(File('${libDir.path}/ExpOk.zip').existsSync(), isTrue);
    });

    test('runningExportComic fails when there are no pages, and exports missing or damaged pages as-is', () async {
      // 1. A comic folder with only cover.jpg and an empty chapter has zero pages -> must fail.
      Directory('${libDir.path}/expEmpty/1').createSync(recursive: true);
      File('${libDir.path}/expEmpty/cover.jpg').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'expEmpty',
        title: 'ExpEmpty',
        directory: 'expEmpty',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      final okEmpty = await runningExportComic(
        ExportComicData('expEmpty', libDir.path, 'ExpEmpty', ['Ep 1'], 'expEmpty'),
      );
      expect(okEmpty, isFalse,
          reason: 'exporting a comic with zero pages must fail');
      expect(File('${libDir.path}/ExpEmpty.zip').existsSync(), isFalse);

      // 2. A comic with already-damaged (0-byte/truncated) or missing pages must still export as-is.
      Directory('${libDir.path}/expBroken/1').createSync(recursive: true);
      Directory('${libDir.path}/expBroken/2').createSync(recursive: true);
      File('${libDir.path}/expBroken/1/0.png').writeAsBytesSync(const []);
      File('${libDir.path}/expBroken/1/2.png').writeAsBytesSync([0x89, 0x50, 0x4e, 0x47]);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'expBroken',
        title: 'ExpBroken',
        directory: 'expBroken',
        chapters: ['Ep 1', 'Ep 2'],
        downloadedChapters: [0, 1],
      );

      final okBroken = await runningExportComic(
        ExportComicData('expBroken', libDir.path, 'ExpBroken', ['Ep 1', 'Ep 2'], 'expBroken'),
      );
      expect(okBroken, isTrue,
          reason: 'a comic that already has missing or damaged pages should still export as-is');
      final out = root.createTempSync('cat1-exp-broken-');
      addTearDown(() {
        if (out.existsSync()) out.deleteSync(recursive: true);
      });
      await unpackZip('${libDir.path}/ExpBroken.zip', out.path);
      expect(File('${out.path}/ExpBroken/Ep 1/0.png').lengthSync(), 0);
      expect(File('${out.path}/ExpBroken/Ep 1/2.png').readAsBytesSync(),
          [0x89, 0x50, 0x4e, 0x47]);
    });

    test('baseline: Webdav.downloadData(config) restores newest valid backup', () async {
      final server = FakeWebdav();
      await server.start();
      addTearDown(server.stop);
      Webdav.reset();
      addTearDown(() {
        Webdav.importer = null;
        Webdav.reset();
      });

      server.files['/100.picadata'] = utf8.encode('old-backup');
      server.files['/200.picadata'] = utf8.encode('new-backup');
      final imported = <String>[];
      Webdav.importer = (path) async {
        imported.add(File(path).readAsStringSync());
        return true;
      };

      final ok = await Webdav.downloadData(server.config);
      expect(ok, isTrue);
      expect(imported, ['new-backup']);
      expect(Webdav.problem, isNull);
    });

    test('Webdav.downloadData(config) must not silently fall back to older backup and report success when newest fails locally', () async {
      final server = FakeWebdav();
      await server.start();
      addTearDown(server.stop);
      Webdav.reset();
      addTearDown(() {
        Webdav.importer = null;
        Webdav.reset();
      });

      server.files['/100.picadata'] = utf8.encode('old-backup');
      server.files['/200.picadata'] = utf8.encode('new-backup');
      final imported = <String>[];
      Webdav.importer = (path) async {
        final content = File(path).readAsStringSync();
        if (content == 'new-backup') {
          // Simulate a transient local failure (e.g. locked DB/cookie file,
          // not a FormatException meaning damaged backup).
          return false;
        }
        imported.add(content);
        return true;
      };

      final ok = await Webdav.downloadData(server.config);
      expect(ok, isFalse,
          reason: 'local merge failure on newest backup must not fall back to older backup as success');
      expect(imported, isEmpty,
          reason: 'must not overwrite local state with older backup when newest is intact');
    });
  });

  group('Category 2: touching or destroying old files before new ones are ready', () {
    late Directory libDir;

    setUp(() async {
      manager.dispose();
      await manager.idle;
      libDir = root.createTempSync('cat2-lib-');
      appdata.settings[22] = libDir.path;
      await manager.init();
    });

    tearDown(() async {
      manager.dispose();
      await manager.idle;
      if (libDir.existsSync()) libDir.deleteSync(recursive: true);
    });

    test('baseline: runningExportComic creates zip without touching unrelated files', () async {
      Directory('${libDir.path}/expSafe/1').createSync(recursive: true);
      File('${libDir.path}/expSafe/1/0.png').writeAsBytesSync(_validPngA);
      final unrelated = File('${libDir.path}/keep.zip')..writeAsStringSync('UNRELATED');

      final ok = await runningExportComic(
        ExportComicData('expSafe', libDir.path, 'ExpSafe', ['Ep 1'], 'expSafe'),
      );
      expect(ok, isTrue);
      expect(unrelated.readAsStringSync(), 'UNRELATED');
    });

    test('runningExportComic failure must not overwrite or delete an existing same-named zip in download dir', () async {
      // Pre-existing user archive with the same name as the comic in download dir.
      final existing = File('${libDir.path}/ExistingZip.zip')
        ..writeAsBytesSync(utf8.encode('PRECIOUS-OLD-ARCHIVE'));
      final originalBytes = existing.readAsBytesSync();

      // Comic folder contains a non-numeric subdirectory so _zipComics fails mid-run.
      Directory('${libDir.path}/existingComic/bad-subdir').createSync(recursive: true);
      File('${libDir.path}/existingComic/1/0.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync(_validPngA);

      final ok = await runningExportComic(
        ExportComicData('existingComic', libDir.path, 'ExistingZip', ['Ep 1'], 'existingComic'),
      );
      expect(ok, isFalse);
      expect(existing.existsSync(), isTrue,
          reason: 'failed comic export must not delete pre-existing same-named zip');
      expect(existing.readAsBytesSync(), originalBytes,
          reason: 'failed comic export must preserve pre-existing zip bytes intact');
    });

    test('baseline: exportDataToFile writes valid backup and leaves unrelated files untouched', () async {
      final outDir = root.createTempSync('cat2-export-ok-');
      addTearDown(() {
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
      });
      final outPath = '${outDir.path}/backup.picadata';
      final unrelated = File('${outDir.path}/other.part')..writeAsStringSync('KEEP');

      await exportDataToFile(false, outPath);
      expect(File(outPath).existsSync(), isTrue);
      expect(unrelated.readAsStringSync(), 'KEEP');
    });

    test('exportDataToFile must not overwrite or delete a pre-existing <outPath>.part file', () async {
      final outDir = root.createTempSync('cat2-export-part-');
      addTearDown(() {
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
      });
      final outPath = '${outDir.path}/backup.picadata';
      final preExistingPart = File('$outPath.part')
        ..writeAsBytesSync(utf8.encode('PRE-EXISTING-PART-DATA'));
      final originalPartBytes = preExistingPart.readAsBytesSync();

      await exportDataToFile(false, outPath);
      expect(File(outPath).existsSync(), isTrue);
      expect(preExistingPart.existsSync(), isTrue,
          reason: 'exportDataToFile must use a unique staging filename instead of clobbering <outPath>.part');
      expect(preExistingPart.readAsBytesSync(), originalPartBytes);
    });

    test('baseline: delete and deleteEpisode succeed cleanly when DB writes succeed', () async {
      Directory('${libDir.path}/delOk/1').createSync(recursive: true);
      Directory('${libDir.path}/delOk/2').createSync(recursive: true);
      File('${libDir.path}/delOk/1/0.png').writeAsBytesSync(_validPngA);
      File('${libDir.path}/delOk/2/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'delOk',
        title: 'DelOk',
        directory: 'delOk',
        chapters: ['Ep 1', 'Ep 2'],
        downloadedChapters: [0, 1],
      );

      final comic = (await manager.getComicOrNull('delOk'))!;
      expect(await manager.deleteEpisode(comic, 1), isNull);
      expect(Directory('${libDir.path}/delOk/2').existsSync(), isFalse);
      expect(Directory('${libDir.path}/delOk/1').existsSync(), isTrue);

      await manager.delete(['delOk']);
      expect(manager.isExists('delOk'), isFalse);
      expect(Directory('${libDir.path}/delOk').existsSync(), isFalse);
    });

    test('delete and deleteEpisode must immediately restore staged directory and in-memory state when DB write fails', () async {
      Directory('${libDir.path}/delFail/1').createSync(recursive: true);
      Directory('${libDir.path}/delFail/2').createSync(recursive: true);
      File('${libDir.path}/delFail/1/0.png').writeAsBytesSync(_validPngA);
      File('${libDir.path}/delFail/2/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'delFail',
        title: 'DelFail',
        directory: 'delFail',
        chapters: ['Ep 1', 'Ep 2'],
        downloadedChapters: [0, 1],
      );

      // Inject DB write failures via triggers (simulating I/O error or disk full).
      final db = sqlite3.open('${libDir.path}/download.db');
      db.execute('''
        CREATE TRIGGER fail_delete_download BEFORE DELETE ON download
        BEGIN SELECT RAISE(ABORT, 'simulated db write error'); END;
      ''');
      db.execute('''
        CREATE TRIGGER fail_insert_download BEFORE INSERT ON download
        BEGIN SELECT RAISE(ABORT, 'simulated db write error'); END;
      ''');
      db.dispose();

      // 1. deleteEpisode fails on DB update: chapter 2 directory and comic.downloadedEps must stay intact immediately.
      final comic = (await manager.getComicOrNull('delFail'))!;
      final epErr = await manager.deleteEpisode(comic, 1);
      expect(epErr, isNotNull);
      expect(Directory('${libDir.path}/delFail/2').existsSync(), isTrue,
          reason: 'failed deleteEpisode must immediately restore chapter directory from .pica-del-*');
      expect(comic.downloadedEps, contains(1),
          reason: 'failed deleteEpisode must not mutate comic.downloadedEps in memory');

      // 2. delete fails on DB delete: comic directory must stay at its original path immediately.
      await expectLater(manager.delete(['delFail']), throwsA(anything));
      expect(manager.isExists('delFail'), isTrue);
      expect(Directory('${libDir.path}/delFail').existsSync(), isTrue,
          reason: 'failed delete must immediately restore comic directory from .pica-del-*');
    });

    test('baseline: importBackup restores original comic_source when late DB commit fails', () async {
      final srcDir = Directory('${App.dataPath}/comic_source');
      if (srcDir.existsSync()) srcDir.deleteSync(recursive: true);
      srcDir.createSync(recursive: true);

      // Prepare backup with an imported source and a history row.
      File('${srcDir.path}/imported.data').writeAsStringSync('{"token":"from-backup"}');
      HistoryManager().clearHistory();
      await HistoryManager().addHistory(makeHistory('import-rollback-target'));
      final backupFile = '${libDir.path}/rollback-src.picadata';
      await exportDataToFile(false, backupFile);

      // Replace local state with precious original login data and clear history.
      File('${srcDir.path}/imported.data').deleteSync();
      File('${srcDir.path}/picacg.data').writeAsStringSync('{"account":["me","secret"]}');
      HistoryManager().clearHistory();

      // Force history commit to fail during import.
      final hdb = sqlite3.open('${App.dataPath}/history.db');
      hdb.execute('''
        CREATE TRIGGER fail_hist_ins BEFORE INSERT ON history
        BEGIN SELECT RAISE(ABORT, 'simulated history commit failure'); END;
      ''');
      hdb.dispose();
      addTearDown(() {
        final db = sqlite3.open('${App.dataPath}/history.db');
        db.execute('DROP TRIGGER IF EXISTS fail_hist_ins;');
        db.dispose();
      });

      await expectLater(
        importBackup(backupFile, manual: true),
        throwsA(anything),
      );
      expect(File('${srcDir.path}/picacg.data').existsSync(), isTrue);
      expect(File('${srcDir.path}/picacg.data').readAsStringSync(),
          '{"account":["me","secret"]}');
    });

    test('importBackup must not delete staged old_sources backup when undoSources fails', () async {
      final srcDir = Directory('${App.dataPath}/comic_source');
      if (srcDir.existsSync()) srcDir.deleteSync(recursive: true);
      srcDir.createSync(recursive: true);

      // Prepare backup with an imported source and a history row.
      File('${srcDir.path}/imported.data').writeAsStringSync('{"token":"from-backup"}');
      HistoryManager().clearHistory();
      await HistoryManager().addHistory(makeHistory('import-rollback-locked'));
      final backupFile = '${libDir.path}/rollback-locked.picadata';
      await exportDataToFile(false, backupFile);

      // Local precious login file before import.
      File('${srcDir.path}/imported.data').deleteSync();
      File('${srcDir.path}/picacg.data').writeAsStringSync('{"account":["me","secret"]}');
      HistoryManager().clearHistory();

      // Force history commit to fail during import.
      final hdb = sqlite3.open('${App.dataPath}/history.db');
      hdb.execute('''
        CREATE TRIGGER fail_hist_ins2 BEFORE INSERT ON history
        BEGIN SELECT RAISE(ABORT, 'simulated history commit failure'); END;
      ''');
      hdb.dispose();
      addTearDown(() {
        final db = sqlite3.open('${App.dataPath}/history.db');
        db.execute('DROP TRIGGER IF EXISTS fail_hist_ins2;');
        db.dispose();
      });

      // Simulate comic_source directory being busy when undoSources tries to delete it.
      await IOOverrides.runWithIOOverrides(
        () async {
          await expectLater(
            importBackup(backupFile, manual: true),
            throwsA(anything),
          );
        },
        _LockDeleteDirOverrides(srcDir.path),
      );

      // Original login file must still exist either in live comic_source or
      // preserved inside staging, never permanently destroyed by finally.
      final surviving = Directory(App.dataPath)
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .where((f) => f.path.endsWith('picacg.data'))
          .toList();
      expect(surviving, isNotEmpty,
          reason: 'finally must not delete staging/old_sources when undoSources failed to restore it');
    });
  });

  group('Category 3: constructed names colliding', () {
    late Directory libDir;

    setUp(() async {
      manager.dispose();
      await manager.idle;
      libDir = Directory.systemTemp.createTempSync('pica-cat3-lib-');
      appdata.settings[22] = libDir.path;
      await manager.init();
    });

    tearDown(() async {
      manager.dispose();
      await manager.idle;
      if (libDir.existsSync()) libDir.deleteSync(recursive: true);
    });

    test('baseline: runningExportComics exports two distinctly named comics with all pages preserved', () async {
      Directory('${libDir.path}/dir1').createSync(recursive: true);
      File('${libDir.path}/dir1/0.png').writeAsBytesSync(_validPngA);
      Directory('${libDir.path}/dir2').createSync(recursive: true);
      File('${libDir.path}/dir2/0.png').writeAsBytesSync(Uint8List.fromList([..._validPngA, 1]));

      final ok = await runningExportComics([
        ExportComicData('c1', libDir.path, 'Alpha', null, 'dir1'),
        ExportComicData('c2', libDir.path, 'Beta', null, 'dir2'),
      ]);
      expect(ok, isTrue);

      final out = root.createTempSync('cat3-unzip-ok-');
      addTearDown(() {
        if (out.existsSync()) out.deleteSync(recursive: true);
      });
      await unpackZip('${libDir.path}/comics.zip', out.path);
      final files = out.listSync(recursive: true).whereType<File>().toList();
      expect(files.length, 2);
    });

    test('runningExportComics must not collide zip paths for same-named or sanitization-colliding comics', () async {
      // Two different comics whose names sanitize to the exact same folder name "Book A".
      final bytes1 = Uint8List.fromList([..._validPngA, 0x11]);
      final bytes2 = Uint8List.fromList([..._validPngA, 0x22]);
      Directory('${libDir.path}/dir1').createSync(recursive: true);
      File('${libDir.path}/dir1/0.png').writeAsBytesSync(bytes1);
      Directory('${libDir.path}/dir2').createSync(recursive: true);
      File('${libDir.path}/dir2/0.png').writeAsBytesSync(bytes2);

      final ok = await runningExportComics([
        ExportComicData('c1', libDir.path, 'Book:A', null, 'dir1'),
        ExportComicData('c2', libDir.path, 'Book?A', null, 'dir2'),
      ]);
      expect(ok, isTrue);

      final out = root.createTempSync('cat3-unzip-collide-');
      addTearDown(() {
        if (out.existsSync()) out.deleteSync(recursive: true);
      });
      await unpackZip('${libDir.path}/comics.zip', out.path);
      final files = out.listSync(recursive: true).whereType<File>().toList();
      expect(files.length, 2,
          reason: 'two distinct comics whose titles collide after sanitization must get distinct zip folders');
    });

    test('baseline: replaceLibrary keeps two non-colliding local comics alongside backup comic', () async {
      Directory('${libDir.path}/LocalA/1').createSync(recursive: true);
      File('${libDir.path}/LocalA/1/0.png').writeAsBytesSync(_validPngA);
      Directory('${libDir.path}/LocalB/1').createSync(recursive: true);
      File('${libDir.path}/LocalB/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'keepA',
        title: 'LocalA',
        directory: 'LocalA',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'keepB',
        title: 'LocalB',
        directory: 'LocalB',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      final staged = root.createTempSync('cat3-staged-ok-');
      addTearDown(() {
        if (staged.existsSync()) staged.deleteSync(recursive: true);
      });
      final db = sqlite3.open('${staged.path}/download.db');
      db.execute('''
        CREATE TABLE download (
          id text primary key, title text, subtitle text,
          time int, directory text, size int, json text
        );
        CREATE TABLE download_series (id text primary key, name text not null);
        CREATE TABLE hd_page (digest text primary key) without rowid;
      ''');
      db.dispose();
      Directory('${staged.path}/FromBackup/1').createSync(recursive: true);
      File('${staged.path}/FromBackup/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${staged.path}/download.db',
        id: 'fromBackup',
        title: 'FromBackup',
        directory: 'FromBackup',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      final finish = await manager.replaceLibrary(staged, keep: ['keepA', 'keepB']);
      await finish(true);
      expect(manager.isExists('keepA'), isTrue);
      expect(manager.isExists('keepB'), isTrue);
      expect(manager.isExists('fromBackup'), isTrue);
    });

    test('replaceLibrary must not assign the same folder name to two kept local comics', () async {
      // Local has "Book" and "(1)Book", both kept when skipping incomplete comics.
      Directory('${libDir.path}/Book/1').createSync(recursive: true);
      File('${libDir.path}/Book/1/0.png').writeAsBytesSync(_validPngA);
      Directory('${libDir.path}/(1)Book/1').createSync(recursive: true);
      File('${libDir.path}/(1)Book/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'keep1',
        title: 'Book',
        directory: 'Book',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'keep2',
        title: '(1)Book',
        directory: '(1)Book',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      // Backup also uses folder "Book" for another comic.
      final staged = root.createTempSync('cat3-staged-collide-');
      addTearDown(() {
        if (staged.existsSync()) staged.deleteSync(recursive: true);
      });
      final db = sqlite3.open('${staged.path}/download.db');
      db.execute('''
        CREATE TABLE download (
          id text primary key, title text, subtitle text,
          time int, directory text, size int, json text
        );
        CREATE TABLE download_series (id text primary key, name text not null);
        CREATE TABLE hd_page (digest text primary key) without rowid;
      ''');
      db.dispose();
      Directory('${staged.path}/Book/1').createSync(recursive: true);
      File('${staged.path}/Book/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${staged.path}/download.db',
        id: 'fromBackup',
        title: 'Book',
        directory: 'Book',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      // Both keep1 ("Book" -> "(1)Book") and keep2 ("(1)Book" -> "(1)Book")
      // collide unless previously assigned names are reserved.
      final finish = await manager.replaceLibrary(staged, keep: ['keep1', 'keep2']);
      await finish(true);
      expect(manager.isExists('keep1'), isTrue);
      expect(manager.isExists('keep2'), isTrue);
      expect(manager.isExists('fromBackup'), isTrue);
      expect(manager.getDirectory('keep1'), isNot(manager.getDirectory('keep2')));
    });

    test('baseline: sanitizeFileName and findFreeName produce Windows-safe names scannable by scanVolume', () {
      final name = findFreeName([libDir.path], sanitizeFileName('Normal Title'));
      Directory('${libDir.path}/$name/1').createSync(recursive: true);
      File('${libDir.path}/$name/1/0.png').writeAsBytesSync(_validPngA);
      final vol = scanVolume(
        libDir.path,
        (id: 'n1', title: 'Normal Title', source: 'picacg', language: '未知', directory: name),
        null,
      );
      expect(vol.complete, isTrue);
    });

    test('sanitizeFileName and findFreeName must strip trailing dots and post-truncation trailing spaces on Windows', () {
      // 1. Trailing dots ("Story...") collapse onto "Story" on Windows and fail childPath().
      final dotName = sanitizeFileName('Story...');
      expect(dotName.endsWith('.'), isFalse,
          reason: 'Windows strips trailing dots, causing "Story..." to collide with "Story" and break childPath');

      // 2. Long name truncated at 255 bytes leaving a trailing space collides with trimmed name on Windows.
      final longName = sanitizeFileName('${'a' * 254} b');
      expect(longName.endsWith(' '), isFalse,
          reason: 'truncation after trim() must not leave trailing spaces that Windows strips');

      // 3. findFreeName must also avoid returning a trailing-dot name.
      Directory('${libDir.path}/Story').createSync();
      final freeName = findFreeName([libDir.path], 'Story...');
      expect(freeName.endsWith('.'), isFalse);
    });
  });

  group('Category 4: concurrent interleaved operations', () {
    late Directory libDir;

    setUp(() async {
      manager.dispose();
      await manager.idle;
      libDir = Directory.systemTemp.createTempSync('pica-cat4-lib-');
      appdata.settings[22] = libDir.path;
      await manager.init();
    });

    tearDown(() async {
      manager.dispose();
      await manager.idle;
      if (libDir.existsSync()) libDir.deleteSync(recursive: true);
    });

    test('baseline: deleting an idle downloaded comic removes it permanently', () async {
      Directory('${libDir.path}/idleBook/1').createSync(recursive: true);
      File('${libDir.path}/idleBook/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'idleBook',
        title: 'IdleBook',
        directory: 'idleBook',
        chapters: ['Ep 1', 'Ep 2'],
        downloadedChapters: [0],
      );

      await manager.delete(['idleBook']);
      expect(manager.isExists('idleBook'), isFalse);
      expect(Directory('${libDir.path}/idleBook').existsSync(), isFalse);
    });

    test('deleting a comic while a new chapter of it is downloading must not let _onFinish resurrect a broken comic', () async {
      // Comic already has chapter 1 downloaded on disk.
      Directory('${libDir.path}/raceBook/1').createSync(recursive: true);
      File('${libDir.path}/raceBook/1/0.png').writeAsBytesSync(_validPngA);
      File('${libDir.path}/raceBook/cover.jpg').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'raceBook',
        title: 'RaceBook',
        directory: 'raceBook',
        chapters: ['Ep 1', 'Ep 2'],
        downloadedChapters: [0],
      );

      final imageStarted = Completer<void>();
      final releaseImage = Completer<void>();
      final comicItem = ComicItem(
        Profile('u', '', '', 0, 0, 'author', '', false, '', ''),
        'RaceBook', '', '', 'author', '', [], [], 0, 0, false, false,
        2, 'raceBook', 1, '', ['Ep 1', 'Ep 2'], [],
      );
      final finishDone = Completer<void>();
      final realTask = _StallablePicacgDownload(
        comicItem,
        [1],
        imageStarted,
        releaseImage,
        () {
          if (!finishDone.isCompleted) finishDone.complete();
        },
        () {},
        () async {},
      );

      manager.downloading.addLast(realTask);
      manager.start();
      await imageStarted.future.timeout(const Duration(seconds: 5));

      // Interleave delete() while chapter 2 is actively downloading.
      var deleteRejected = false;
      try {
        await manager.delete(['raceBook']);
      } catch (_) {
        deleteRejected = true;
      }

      // Let the in-flight chapter download resume and settle.
      releaseImage.complete();
      await Future.any([
        finishDone.future,
        Future<void>.delayed(const Duration(seconds: 1)),
      ]);
      await manager.idle;

      if (!deleteRejected) {
        // If delete succeeded, it must have canceled the in-flight download so
        // it cannot recreate the deleted directory or fire onFinish (which
        // calls _addToDb and resurrects a broken comic without chapter 1).
        expect(finishDone.isCompleted, isFalse,
            reason: 'delete() must cancel or reject an in-flight download for the same comic');
        expect(Directory('${libDir.path}/raceBook').existsSync(), isFalse,
            reason: 'in-flight download must not recreate deleted comic directory');
      } else {
        // Or delete must reject while the comic is actively queued, preserving chapter 1.
        expect(Directory('${libDir.path}/raceBook/1/0.png').existsSync(), isTrue);
      }
    });

    test('baseline: sequential exportDataToFile(true) followed by importBackup both succeed cleanly', () async {
      // Create a backup containing a different comic "incomingBook".
      Directory('${libDir.path}/incomingBook/1').createSync(recursive: true);
      File('${libDir.path}/incomingBook/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'incomingBook',
        title: 'IncomingBook',
        directory: 'incomingBook',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );
      final incomingZip = '${root.path}/cat4-incoming-seq.picadata';
      addTearDown(() => File(incomingZip).deleteIgnoreError());
      await exportDataToFile(true, incomingZip);

      // Reset library to local comic "localBook".
      await manager.delete(['incomingBook']);
      Directory('${libDir.path}/localBook/1').createSync(recursive: true);
      for (int i = 0; i < 40; i++) {
        File('${libDir.path}/localBook/1/$i.png').writeAsBytesSync(_validPngA);
      }
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'localBook',
        title: 'LocalBook',
        directory: 'localBook',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      final outZip = '${root.path}/cat4-export-seq.picadata';
      addTearDown(() => File(outZip).deleteIgnoreError());
      await exportDataToFile(true, outZip);
      await Webdav.exclusive(() => importBackup(incomingZip, manual: true));
      expect(File(outZip).existsSync(), isTrue);
      expect(manager.isExists('incomingBook'), isTrue);
    });

    test('exportDataToFile(true) interleaved with manual importBackup must serialize and preserve a valid exported archive', () async {
      // Prepare incoming backup with "incomingBook".
      Directory('${libDir.path}/incomingBook/1').createSync(recursive: true);
      File('${libDir.path}/incomingBook/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'incomingBook',
        title: 'IncomingBook',
        directory: 'incomingBook',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );
      final incomingZip = '${root.path}/cat4-incoming-race.picadata';
      addTearDown(() => File(incomingZip).deleteIgnoreError());
      await exportDataToFile(true, incomingZip);

      // Populate local library with incompressible-ish valid BMP pages so isolate
      // zip packing reliably overlaps with the tiny incoming backup import.
      await manager.delete(['incomingBook']);
      final bigBmp = Uint8List(54 + 512 * 512 * 3);
      final bd = ByteData.sublistView(bigBmp);
      bigBmp[0] = 0x42; // 'B'
      bigBmp[1] = 0x4d; // 'M'
      bd.setUint32(2, bigBmp.length, Endian.little);
      bd.setUint32(10, 54, Endian.little);
      bd.setUint32(14, 40, Endian.little);
      bd.setInt32(18, 512, Endian.little);
      bd.setInt32(22, 512, Endian.little);
      bd.setUint16(26, 1, Endian.little);
      bd.setUint16(28, 24, Endian.little);
      // Fill pixel data with pseudo-random bytes so DEFLATE takes non-trivial time.
      var seed = 0x12345678;
      for (int i = 54; i < bigBmp.length; i++) {
        seed = (seed * 1103515245 + 12345) & 0x7fffffff;
        bigBmp[i] = (seed >> 16) & 0xff;
      }
      for (int b = 0; b < 6; b++) {
        final dir = Directory('${libDir.path}/localBook$b/1')..createSync(recursive: true);
        for (int i = 0; i < 4; i++) {
          File('${dir.path}/$i.bmp').writeAsBytesSync(bigBmp);
        }
        _insertPicacgComic(
          '${libDir.path}/download.db',
          id: 'localBook$b',
          title: 'LocalBook$b',
          directory: 'localBook$b',
          chapters: ['Ep 1'],
          downloadedChapters: [0],
        );
      }

      final outZip = '${root.path}/cat4-export-race.picadata';
      addTearDown(() => File(outZip).deleteIgnoreError());

      // Start full export, then immediately start manual import concurrently.
      final exportFuture = exportDataToFile(true, outZip);
      final importFuture = Webdav.exclusive(() => importBackup(incomingZip, manual: true));

      final results = await Future.wait<Object?>([
        exportFuture.then<Object?>((v) => v, onError: (e) => e),
        importFuture.then<Object?>((v) => v, onError: (e) => e),
      ]);

      expect(results[0], isA<String>(),
          reason: 'full export must serialize with manual import instead of failing mid-pack: ${results[0]}');
      expect(results[1], isA<Map<String, dynamic>>(),
          reason: 'manual import must succeed cleanly after serialized export: ${results[1]}');

      // Verify the exported backup is actually intact via checkLibrary.
      final checkDir = root.createTempSync('cat4-check-export-');
      addTearDown(() {
        if (checkDir.existsSync()) checkDir.deleteSync(recursive: true);
      });
      await unpackZip(outZip, checkDir.path);
      expect(await DownloadManager.checkLibrary(Directory('${checkDir.path}/download')), isTrue);
    });

    test('baseline: delete works normally after updatePath finishes', () async {
      Directory('${libDir.path}/moveBook/1').createSync(recursive: true);
      File('${libDir.path}/moveBook/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'moveBook',
        title: 'MoveBook',
        directory: 'moveBook',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );
      final newDir = Directory.systemTemp.createTempSync('pica-cat4-move-ok-');
      addTearDown(() async {
        manager.dispose();
        await manager.idle;
        if (newDir.existsSync()) newDir.deleteSync(recursive: true);
      });

      expect(await manager.updatePath(newDir.path, transform: true), 'ok');
      await manager.delete(['moveBook']);
      expect(manager.isExists('moveBook'), isFalse);
    });

    test('delete must reject while updatePath is in progress instead of corrupting the transfer or crashing', () async {
      Directory('${libDir.path}/moveBook/1').createSync(recursive: true);
      File('${libDir.path}/moveBook/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'moveBook',
        title: 'MoveBook',
        directory: 'moveBook',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );
      final newDir = Directory.systemTemp.createTempSync('pica-cat4-move-race-');
      addTearDown(() async {
        manager.dispose();
        await manager.idle;
        if (newDir.existsSync()) newDir.deleteSync(recursive: true);
      });

      // Start updatePath(transform: true); it suspends at `await copyDirectory(...)`
      // with `_changingPath == true`.
      final moveFuture = manager.updatePath(newDir.path, transform: true);
      // Immediately attempt delete() while _changingPath is true.
      Object? deleteError;
      try {
        await manager.delete(['moveBook']);
      } catch (e) {
        deleteError = e;
      }
      final moveRes = await moveFuture;

      expect(deleteError, isA<StateError>(),
          reason: 'delete() must check _changingPath and reject with StateError while updatePath is running');
      expect(moveRes, 'ok',
          reason: 'updatePath must not be aborted by an interleaved delete()');
      expect(manager.isExists('moveBook'), isTrue);
      expect(File('${newDir.path}/moveBook/1/0.png').existsSync(), isTrue);
    });
  });

  group('Category 5: user-facing outcome mismatch (false success / false failure)', () {
    late Directory libDir;

    setUp(() async {
      manager.dispose();
      await manager.idle;
      libDir = Directory.systemTemp.createTempSync('pica-cat5-lib-');
      appdata.settings[22] = libDir.path;
      await manager.init();
    });

    tearDown(() async {
      manager.dispose();
      await manager.idle;
      if (libDir.existsSync()) libDir.deleteSync(recursive: true);
    });

    test('baseline: exportComic saves zip to external desktop destination and returns true', () async {
      Directory('${libDir.path}/comicOut/1').createSync(recursive: true);
      File('${libDir.path}/comicOut/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'comicOut',
        title: 'ComicOut',
        directory: 'comicOut',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      final outDir = Directory.systemTemp.createTempSync('pica-cat5-out-');
      addTearDown(() {
        if (outDir.existsSync()) outDir.deleteSync(recursive: true);
      });
      final target = '${outDir.path}/ComicOut.zip';
      final prevPicker = FileSelectorPlatform.instance;
      FileSelectorPlatform.instance = _SaveLocationPicker(target);
      addTearDown(() => FileSelectorPlatform.instance = prevPicker);

      final ok = await exportComic('comicOut', 'ComicOut', ['Ep 1']);
      expect(ok, isTrue);
      expect(File(target).existsSync(), isTrue);
      expect(File(target).lengthSync(), greaterThan(0));
    });

    test('exportComic must not report success when user cancels save dialog or saves to same path in download dir', () async {
      Directory('${libDir.path}/comicSelf/1').createSync(recursive: true);
      File('${libDir.path}/comicSelf/1/0.png').writeAsBytesSync(_validPngA);
      _insertPicacgComic(
        '${libDir.path}/download.db',
        id: 'comicSelf',
        title: 'ComicSelf',
        directory: 'comicSelf',
        chapters: ['Ep 1'],
        downloadedChapters: [0],
      );

      final prevPicker = FileSelectorPlatform.instance;
      addTearDown(() => FileSelectorPlatform.instance = prevPicker);

      // 1. User chooses the default filename inside the download directory itself:
      // exportComic deletes `${data.path}/${name}.zip` right after saving, yet returns true.
      final samePath = '${libDir.path}$pathSep${'ComicSelf'}.zip';
      FileSelectorPlatform.instance = _SaveLocationPicker(samePath);
      final okSame = await exportComic('comicSelf', 'ComicSelf', ['Ep 1']);
      expect(okSame, isTrue);
      expect(File(samePath).existsSync(), isTrue,
          reason: 'exportComic returned true but deleted the saved zip file at the chosen destination');

      // 2. User cancels the save dialog: nothing was saved so it must not return true.
      FileSelectorPlatform.instance = _SaveLocationPicker(null);
      final okCancel = await exportComic('comicSelf', 'ComicSelf', ['Ep 1']);
      expect(okCancel, isFalse,
          reason: 'canceled exportComic save dialog must not report success');
    });

    test('baseline: Webdav.uploadData(config) uploads backup and succeeds with valid 4-part config', () async {
      final server = FakeWebdav();
      await server.start();
      addTearDown(server.stop);
      Webdav.reset();
      addTearDown(Webdav.reset);

      final ok = await Webdav.uploadData(server.config);
      expect(ok, isTrue);
      expect(server.files.keys.where((k) => k.endsWith('.picadata')), isNotEmpty);
    });

    test('Webdav.uploadData(config) and downloadData(config) must fail with error when explicit config is invalid (e.g. password contains semicolon)', () async {
      final server = FakeWebdav();
      await server.start();
      addTearDown(server.stop);
      Webdav.reset();
      addTearDown(Webdav.reset);

      // Password containing ";" splits into 5 parts so _parse() returns null.
      final badConfig = '${server.url};user;pass;word;/';
      final uploadOk = await Webdav.uploadData(badConfig);
      expect(uploadOk, isFalse,
          reason: 'explicit Webdav.uploadData(config) with unparseable config must fail instead of silently returning true');
      expect(Webdav.problem, isNotNull);
      expect(server.requests, isEmpty);

      final downloadOk = await Webdav.downloadData(badConfig);
      expect(downloadOk, isFalse,
          reason: 'explicit Webdav.downloadData(config) with unparseable config must fail instead of silently returning true');
    });
  });
}
