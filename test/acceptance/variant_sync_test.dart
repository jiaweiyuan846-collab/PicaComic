// Variant audit tests for download, backup, sync, data clearing, and path moves.
// Each must-fix bug pairs a normal baseline (passes) with a regression test
// (currently fails on the audited commit).
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/library/fingerprint.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/picacg_network/models.dart';
import 'package:pica_comic/network/picacg_network/picacg_download_model.dart';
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
  });
}
