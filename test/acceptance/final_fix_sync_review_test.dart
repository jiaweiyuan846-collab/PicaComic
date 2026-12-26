// Pre-review tests for batch-1 sync/download fixes (b362b3a9..c195b2be).
// Each group pairs a normal baseline (must pass) with a regression found in
// the fix itself (expected to fail on the current code without modifying lib/).
@Timeout(Duration(minutes: 3))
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
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_harness.dart';

/// Real [DownloadingHtComic] with only network fetches stubbed, so it goes
/// through the exact production start -> save -> toDownloadedItem -> DB flow.
class _FakeHtDownloadingItem extends DownloadingHtComic {
  _FakeHtDownloadingItem(
    HtComicInfo comic,
    this.actualImageCount,
    DownloadProgressCallback whenFinish,
    DownloadProgressCallback whenError,
    DownloadProgressCallbackAsync updateInfo,
  ) : super(comic, whenFinish, whenError, updateInfo, 'Ht${comic.id}');

  final int actualImageCount;

  @override
  Future<Map<int, List<String>>> getLinks() async => {
        0: [for (int i = 0; i < actualImageCount; i++) 'http://local/$i.png'],
      };

  @override
  Future<void> downloadCover() async {
    final file = File('$path/cover.jpg');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(png);
  }

  @override
  Stream<DownloadProgress> downloadImage(String link) async* {
    yield DownloadProgress(1, 1, link, '', Uint8List.fromList(png));
  }
}

/// Download item whose image save holds [FolderWork] open until [release] is
/// completed, letting tests observe state before async folder removal finishes.
class _HeldSaveItem extends DownloadingItem {
  _HeldSaveItem(
    String id, {
    required this.onSaveStarted,
    required this.releaseSave,
    String? directory,
  }) : super.fromMap({
          'id': id,
          'type': DownloadType.hitomi.index,
          'directory': directory,
          '_downloadedNum': 0,
          '_downloadingEp': 0,
          'index': 0,
          'links': {
            '0': ['a', 'b']
          },
        }, null, null, null);

  final Completer<void> onSaveStarted;
  final Completer<void> releaseSave;

  @override
  String get cover => '';

  @override
  Future<void> downloadCover() async {}

  @override
  Stream<DownloadProgress> downloadImage(String link) async* {
    if (!onSaveStarted.isCompleted) {
      // Hold FolderWork directly so _removeFolders must wait just like during
      // a slow page write or archive unpack.
      unawaited(FolderWork.add(path, releaseSave.future));
      onSaveStarted.complete();
    }
    yield DownloadProgress(1, 1, link, '', Uint8List.fromList(png));
  }

  @override
  String get title => id;

  @override
  Map<String, dynamic> toMap() => toBaseMap();

  @override
  Future<Map<int, List<String>>> getLinks() async => {
        0: ['a', 'b']
      };

  @override
  DownloadedItem toDownloadedItem() => throw UnimplementedError();
}

/// Simulates a genuinely full volume where both overwriting [targetPath] and
/// copying the staged old backup to a new `.bak` file fail with ENOSPC, while
/// same-volume `rename` (metadata-only, zero new blocks) still succeeds.
final class _TrulyFullDisk extends IOOverrides {
  _TrulyFullDisk(this.targetPath, this.bakDir);

  final String targetPath;
  final String bakDir;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return _TrulyFullFile(file, targetPath, bakDir);
  }
}

class _TrulyFullFile implements File {
  _TrulyFullFile(this.file, this.targetPath, this.bakDir);

  final File file;
  final String targetPath;
  final String bakDir;

  @override
  String get path => file.path;

  @override
  Uri get uri => file.uri;

  @override
  bool existsSync() => file.existsSync();

  @override
  int lengthSync() => file.lengthSync();

  @override
  Future<File> copy(String newPath) async {
    final normDest = newPath.replaceAll('\\', '/');
    final normBak = bakDir.replaceAll('\\', '/');
    if (normDest.startsWith('$normBak/') && normDest.endsWith('.bak')) {
      throw FileSystemException('No space left on device', newPath);
    }
    return file.copy(newPath);
  }

  @override
  File copySync(String newPath) => file.copySync(newPath);

  @override
  Future<File> rename(String newPath) => file.rename(newPath);

  @override
  File renameSync(String newPath) => file.renameSync(newPath);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);

  @override
  void deleteSync({bool recursive = false}) =>
      file.deleteSync(recursive: recursive);

  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      file.openRead(start, end);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final opened = await file.open(mode: mode);
    if (path != targetPath || mode == FileMode.read) return opened;
    await opened.writeFrom([1, 2, 3]);
    await opened.close();
    throw FileSystemException('No space left on device', path);
  }

  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) =>
      file.openSync(mode: mode);

  @override
  void createSync({bool recursive = false, bool exclusive = false}) =>
      file.createSync(recursive: recursive, exclusive: exclusive);

  @override
  void writeAsStringSync(String contents,
          {FileMode mode = FileMode.write,
          Encoding encoding = utf8,
          bool flush = false}) =>
      file.writeAsStringSync(contents,
          mode: mode, encoding: encoding, flush: flush);

  @override
  void writeAsBytesSync(List<int> bytes,
          {FileMode mode = FileMode.write, bool flush = false}) =>
      file.writeAsBytesSync(bytes, mode: mode, flush: flush);

  @override
  Uint8List readAsBytesSync() => file.readAsBytesSync();

  @override
  String readAsStringSync({Encoding encoding = utf8}) =>
      file.readAsStringSync(encoding: encoding);

  @override
  Directory get parent => file.parent;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

Map<String, dynamic> _customComic(String id) => {
      'comicSize': 1.0,
      'downloadedEps': [0],
      'chapters': null,
      'id': id,
      'name': id,
      'subTitle': '',
      'tags': <String>[],
      'sourceKey': 'src',
      'sourceName': 'Source',
      'cover': '',
      'comicId': id,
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
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });

  tearDown(() async {
    appdata.settings[45] = '';
    await Webdav.idle;
    manager.downloading.clear();
    manager.dispose();
    await manager.idle;
    await deleteLibraries();
  });

  tearDownAll(() {
    SingleInstanceCookieJar.instance?.dispose();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Open SQLite handles on Windows may prevent removing root.
    }
  });

  File write(String name, [List<int>? data]) => File('${manager.path}/$name')
    ..createSync(recursive: true)
    ..writeAsBytesSync(data ?? png);

  void insertComic(String id, String folder, Map<String, dynamic> json) {
    write('$folder/cover.jpg');
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)',
        [id, folder, '', 1700000000000, folder, 1.0, jsonEncode(json)]);
    db.dispose();
  }

  // ---------------------------------------------------------------------------
  // Issue 1 (Focus 1): Normal HtManga comic misclassified as incomplete on restore
  // ---------------------------------------------------------------------------
  group('Issue 1: HtManga pageCount mismatch between detail page and getImages',
      skip: zipMissing, () {
    late String backup;
    setUp(() => backup = '${root.path}/ht_backup.picadata');
    tearDown(() {
      if (File(backup).existsSync()) File(backup).deleteSync();
    });

    Future<void> downloadHtComic({
      required String id,
      required int detailPages,
      required int actualImages,
    }) async {
      final info = HtComicInfo(
        id,
        '',
        'ht-$id',
        'cat',
        detailPages,
        const {},
        '',
        'uploader',
        '',
        1,
        const [],
      );
      final done = Completer<void>();
      late _FakeHtDownloadingItem item;
      item = _FakeHtDownloadingItem(
        info,
        actualImages,
        () async {
          final downloaded = await item.toDownloadedItem();
          manager.downloading.removeFirst();
          manager.isDownloading = false;
          final db = sqlite3.open('${manager.path}/download.db');
          db.execute('INSERT OR REPLACE INTO download VALUES (?,?,?,?,?,?,?)', [
            downloaded.id,
            downloaded.name,
            downloaded.subTitle,
            DateTime.now().millisecondsSinceEpoch,
            item.directory!,
            downloaded.comicSize ?? 1.0,
            jsonEncode(downloaded.toJson()),
          ]);
          db.dispose();
          done.complete();
        },
        () => done.completeError(StateError('HtManga download failed')),
        () async {},
      );
      manager.downloading.add(item);
      manager.start();
      await done.future;
      await manager.idle;
    }

    test(
        'baseline: HtManga comic with matching detail pages and image list restores cleanly',
        () async {
      await downloadHtComic(id: '101', detailPages: 4, actualImages: 4);
      await exportDataToFile(true, backup);
      FileSelectorPlatform.instance = TestFilePicker(backup);
      expect(
        await importData(
            null, false, (names) async => fail('unexpected skip prompt: $names')),
        isTrue,
        reason: importMessage,
      );
      expect(await manager.getComicLength('Ht101'), 4);
    });

    test(
        'regression: HtManga comic downloaded completely (4 images) when detail label says 5 pages must restore without IncompleteLibrary',
        () async {
      await downloadHtComic(id: '102', detailPages: 5, actualImages: 4);
      expect(await manager.getComicLength('Ht102'), 4);
      await exportDataToFile(true, backup);

      FileSelectorPlatform.instance = TestFilePicker(backup);
      expect(
        await importData(
            null, false, (names) async => fail('misclassified normal comic as incomplete: $names')),
        isTrue,
        reason: importMessage,
      );
      expect(await manager.getComicLength('Ht102'), 4);
    });
  });

  // ---------------------------------------------------------------------------
  // Issue 2 (Focus 5): Deleting a comic during full export produces a broken backup
  // ---------------------------------------------------------------------------
  group('Issue 2: deleting a finished comic while exporting full backup',
      skip: zipMissing, () {
    late String backup;
    setUp(() => backup = '${root.path}/export_race.picadata');
    tearDown(() {
      if (File(backup).existsSync()) File(backup).deleteSync();
    });

    void seedTwoBooks() {
      insertComic('src-a_big', 'a_big', _customComic('src-a_big'));
      // Enough payload in a_big so the export isolate takes tens of ms.
      final payload = Uint8List.fromList([
        ...png,
        for (int b = 0; b < 64 * 1024; b++) (b * 31) & 0xff,
      ]);
      for (int i = 0; i < 40; i++) {
        write('a_big/$i.png', payload);
      }
      insertComic('src-z_target', 'z_target', _customComic('src-z_target'));
      write('z_target/0.png');
    }

    test('baseline: uninterrupted full export produces a restorable backup',
        () async {
      seedTwoBooks();
      await exportDataToFile(true, backup);
      FileSelectorPlatform.instance = TestFilePicker(backup);
      expect(await importData(), isTrue, reason: importMessage);
      expect(manager.isExists('src-a_big'), isTrue);
      expect(manager.isExists('src-z_target'), isTrue);
    });

    test(
        'regression: deleting a comic during full export must either fail preserving old backup or produce a restorable backup',
        () async {
      seedTwoBooks();
      await exportDataToFile(true, backup);
      final healthyBefore = File(backup).readAsBytesSync();

      // Add a sizable source file so _exportData spends time compressing
      // staging before calling Directory(library).listSync().
      final bigSource = File('${root.path}/comic_source/large_src.data')
        ..writeAsBytesSync(Uint8List.fromList([
          for (int i = 0; i < 4 * 1024 * 1024; i++) (i * 73 + (i >> 8)) & 0xff,
        ]));
      addTearDown(() {
        if (bigSource.existsSync()) bigSource.deleteSync();
      });

      var succeeded = false;
      final exporting = exportDataToFile(true, backup).then((_) {
        succeeded = true;
      }, onError: (_) {
        succeeded = false;
      });
      // Immediately delete z_target right after _prepareExport took the DB snapshot,
      // before the background isolate finishes compressing staging and lists library.
      await manager.delete(['src-z_target']);
      await exporting;

      if (!succeeded) {
        expect(File(backup).readAsBytesSync(), healthyBefore);
      } else {
        // Rule 1: a backup reported as successfully exported must be restorable.
        final unpacked = root.createTempSync('check-export-');
        addTearDown(() => unpacked.deleteSync(recursive: true));
        await unpackZip(backup, unpacked.path);
        await expectLater(
          DownloadManager.checkLibrary(Directory('${unpacked.path}/download')),
          completes,
          reason:
              'exportDataToFile returned success and overwrote the old backup '
              'with a zip whose download.db references deleted comic z_target',
        );
      }
    });
  });

  // ---------------------------------------------------------------------------
  // Issue 3 (Focus 5): Truly full disk during _writeInPlace deletes old backup
  // ---------------------------------------------------------------------------
  group('Issue 3: _writeInPlace fallback loses old backup when disk is full',
      skip: zipMissing, () {
    late File out;
    late Uint8List before;

    setUp(() async {
      out = File('${root.path}/inplace_saved.picadata');
      await exportDataToFile(false, out.path);
      before = out.readAsBytesSync();
      appdata.favoriteTags = {'changed_tag'};
    });

    tearDown(() {
      appdata.favoriteTags = {};
      final lockDir = Directory('${out.path}.part');
      if (lockDir.existsSync()) lockDir.deleteSync(recursive: true);
      if (out.existsSync()) out.deleteSync();
      for (final f in root.listSync().whereType<File>()) {
        if (f.path.endsWith('.bak')) f.deleteSync();
      }
    });

    test('baseline: in-place export succeeds when disk has space', () async {
      Directory('${out.path}.part').createSync();
      await exportDataToFile(false, out.path);
      expect(out.readAsBytesSync(), isNot(before));
    });

    test(
        'regression: when target and .bak copy both fail with ENOSPC, old backup must still survive on disk',
        () async {
      Directory('${out.path}.part').createSync();
      await IOOverrides.runWithIOOverrides(
        () => expectLater(
            exportDataToFile(false, out.path), throwsA(anything)),
        _TrulyFullDisk(out.path, root.path),
      );

      final candidates = <File>[
        if (out.existsSync()) out,
        ...root
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.bak')),
        if (Directory('${App.cachePath}/export_staging').existsSync())
          ...Directory('${App.cachePath}/export_staging')
              .listSync(recursive: true)
              .whereType<File>(),
      ];
      final preserved = candidates.any((f) {
        final bytes = f.readAsBytesSync();
        if (bytes.length != before.length) return false;
        for (int i = 0; i < bytes.length; i++) {
          if (bytes[i] != before[i]) return false;
        }
        return true;
      });
      expect(
        preserved,
        isTrue,
        reason: 'Old backup was overwritten in-place, fallback copy failed on '
            'full disk, and finally deleted staging/old',
      );
    });
  });

  // ---------------------------------------------------------------------------
  // Issue 4 (Focus 5): Full export saved inside download folder packs own .part
  // ---------------------------------------------------------------------------
  group('Issue 4: exporting full backup into download directory',
      skip: zipMissing, () {
    test(
        'baseline: exporting full backup outside download directory leaves no .part inside zip',
        () async {
      insertComic('src-book', 'book', _customComic('src-book'));
      write('book/0.png');
      final out = '${root.path}/outside.picadata';
      addTearDown(() {
        if (File(out).existsSync()) File(out).deleteSync();
      });

      await exportDataToFile(true, out);
      final unpacked = root.createTempSync('outside-check-');
      addTearDown(() => unpacked.deleteSync(recursive: true));
      await unpackZip(out, unpacked.path);
      final files = unpacked
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path.replaceAll('\\', '/'));
      expect(files.where((p) => p.endsWith('.part')), isEmpty);
    });

    test(
        'regression: exporting full backup into download directory must not include its own .part file or fail',
        () async {
      insertComic('src-book', 'book', _customComic('src-book'));
      write('book/0.png');
      final out = '${manager.path}/inside.picadata';

      await exportDataToFile(true, out);
      final unpacked = root.createTempSync('inside-check-');
      addTearDown(() => unpacked.deleteSync(recursive: true));
      await unpackZip(out, unpacked.path);
      final files = unpacked
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path.replaceAll('\\', '/'))
          .toList();
      expect(
        files.where((p) => p.endsWith('.part')),
        isEmpty,
        reason: '_exportData packed its own active inside.picadata.part file',
      );
    });
  });

  // ---------------------------------------------------------------------------
  // Issue 5 (Focus 4): Canceling unstarted task (directory == null) deletes "null"
  // ---------------------------------------------------------------------------
  group('Issue 5: canceling unstarted task with null directory', () {
    test(
        'baseline: canceling a started task only deletes its own folder and keeps comic named null',
        () async {
      insertComic('src-null', 'null', _customComic('src-null'));
      final victimPage = write('null/0.png');

      final started = Completer<void>();
      final release = Completer<void>()..complete();
      final item = _HeldSaveItem('other-book',
          onSaveStarted: started, releaseSave: release, directory: 'other-book');
      write('other-book/0.png');
      manager.downloading.add(item);
      manager.cancel(item.id);
      await manager.idle;

      expect(Directory('${manager.path}/other-book').existsSync(), isFalse);
      expect(victimPage.existsSync(), isTrue);
    });

    test(
        'regression: canceling an unstarted queued task (directory == null) must not delete existing folder named null',
        () async {
      insertComic('src-null', 'null', _customComic('src-null'));
      final victimPage = write('null/0.png');

      final item = _HeldSaveItem(
        'unstarted-book',
        onSaveStarted: Completer<void>(),
        releaseSave: Completer<void>(),
        directory: null,
      );
      manager.downloading.add(item);
      manager.cancel(item.id);
      await manager.idle;

      expect(
        victimPage.existsSync(),
        isTrue,
        reason: 'stop() resolved "\$downloadPath/\$directory" to ".../null" '
            'and recursively deleted the existing comic directory named "null"',
      );
    });
  });

  // ---------------------------------------------------------------------------
  // Issue 6 (Focus 4): Cancel clears queue before async folder delete is tracked
  // ---------------------------------------------------------------------------
  group('Issue 6: cancel leaves orphan folder if app closes before async delete',
      () {
    test('baseline: waiting for idle after cancel removes folder cleanly',
        () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final item = _HeldSaveItem('clean-cancel',
          onSaveStarted: started,
          releaseSave: release,
          directory: 'clean-cancel');
      write('clean-cancel/0.png');
      manager.downloading.add(item);
      manager.start();
      await started.future;

      manager.cancel(item.id);
      release.complete();
      await manager.idle;
      expect(Directory('${manager.path}/clean-cancel').existsSync(), isFalse);
    });

    test(
        'regression: while async folder removal is still pending after cancel, folder must stay tracked in queue or pending_delete for next startup',
        () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final item = _HeldSaveItem('orphan-cancel',
          onSaveStarted: started,
          releaseSave: release,
          directory: 'orphan-cancel');
      write('orphan-cancel/0.png');
      manager.downloading.add(item);
      manager.start();
      await started.future;

      manager.cancel(item.id);
      // Wait for newDownload.json flush (what persists before app exit), while
      // FolderWork is still busy so _removeFolders has not deleted the folder.
      await Future.delayed(const Duration(milliseconds: 50));

      try {
        final folderStillExists =
            Directory('${manager.path}/orphan-cancel').existsSync();
        expect(folderStillExists, isTrue);

        final savedQueue = jsonDecode(
                File('${manager.path}/newDownload.json').readAsStringSync())
            ['downloading'] as List;
        final db = sqlite3.open('${manager.path}/download.db');
        final pending = db.select('SELECT staged, target FROM pending_delete');
        db.dispose();

        final trackedInQueue =
            savedQueue.any((e) => e['directory'] == 'orphan-cancel');
        final trackedInPendingDelete = pending.any((r) =>
            r['target'] == 'orphan-cancel' || r['staged'] == 'orphan-cancel');

        expect(
          trackedInQueue || trackedInPendingDelete,
          isTrue,
          reason: 'newDownload.json is already empty and pending_delete has no '
              'entry while orphan-cancel is still on disk; closing the app now '
              'leaves an unrecoverable orphan folder on next startup',
        );
      } finally {
        release.complete();
        await manager.idle;
      }
    });
  });

  // ---------------------------------------------------------------------------
  // Issue 7 (Focus 3): clearUserData locks UI with bare "Loading" during stalled sync
  // ---------------------------------------------------------------------------
  group('Issue 7: clearUserData UI feedback and responsiveness on stalled sync',
      () {
    testWidgets('baseline: clearUserData completes promptly without running sync',
        (tester) async {
      final path = appdata.settings[22];
      await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => clearUserData(context),
            child: const Text('clear'),
          ),
        ),
      ));

      await tester.tap(find.text('clear'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('继续'));
      for (int i = 0; i < 20; i++) {
        await tester.runAsync(
            () => Future.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
        if (find.text('Loading').evaluate().isEmpty) break;
      }

      expect(find.text('Loading'), findsNothing);
      await tester.runAsync(() => Webdav.idle);
      appdata.settings[22] = path;
      appdata.settings[50] = 'cn';
      appdata.settings[82] = '000000000000';
    });

    testWidgets(
        'regression: clearUserData during a stalled WebDAV sync must explain waiting for sync or offer cancel instead of a bare non-cancelable Loading dialog',
        (tester) async {
      final path = appdata.settings[22];
      final release = Completer<void>();
      // Hold the exact Webdav.exclusive lock that an in-flight WebDAV sync
      // (300s send/receive timeout) holds while waiting on a stalled network.
      final stalledSync = Webdav.exclusive(() => release.future);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await tester.runAsync(() => Webdav.idle);
        appdata.settings[22] = path;
        appdata.settings[50] = 'cn';
        appdata.settings[82] = '000000000000';
      });

      await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => clearUserData(context),
            child: const Text('clear'),
          ),
        ),
      ));

      await tester.tap(find.text('clear'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('继续'));
      // Let the confirmation AlertDialog finish its exit animation while the
      // loading Dialog stays blocked on the stalled WebDAV sync.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      final texts = tester
          .widgetList<Text>(find.descendant(
              of: find.byType(Dialog), matching: find.byType(Text)))
          .map((w) => w.data ?? '')
          .toList();
      final hasSyncHint = texts.any((t) => t.contains('同步'));
      final hasCancel = texts.any((t) => t == '取消' || t == 'Cancel');

      // Release the stalled sync so clearAppdata finishes cleanly.
      release.complete();
      await tester.runAsync(() => stalledSync);
      for (int i = 0; i < 20; i++) {
        await tester.runAsync(
            () => Future.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
        if (find.text('Loading').evaluate().isEmpty) break;
      }
      await tester.runAsync(() => Webdav.idle);

      expect(
        hasSyncHint || hasCancel,
        isTrue,
        reason: 'clearUserData blocks the UI behind an uncancelable bare '
            '"Loading" dialog (texts=$texts) while waiting for WebDAV sync '
            '(which has a 300s send/receive timeout)',
      );
    });
  });
}
