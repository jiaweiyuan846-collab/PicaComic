// Pre-review regression tests for the merged batch-1 variant fixes.
// Each finding pairs a normal baseline (passes) with a failing regression test
// demonstrating a remaining defect on the merged code.
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_harness.dart';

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

  group('M9 follow-up: _importSources internal rollback failure', () {
    late Directory libDir;

    setUp(() async {
      manager.dispose();
      await manager.idle;
      libDir = root.createTempSync('review-m9-lib-');
      appdata.settings[22] = libDir.path;
      await manager.init();
    });

    tearDown(() async {
      manager.dispose();
      await manager.idle;
      if (libDir.existsSync()) libDir.deleteSync(recursive: true);
    });

    test(
      'baseline: when installing backup comic_source fails and internal rollback succeeds, original comic_source is restored cleanly',
      () async {
        final srcDir = Directory('${App.dataPath}/comic_source');
        if (srcDir.existsSync()) srcDir.deleteSync(recursive: true);
        srcDir.createSync(recursive: true);
        final recoveryDir = Directory('${App.dataPath}/import_recovery');
        if (recoveryDir.existsSync()) recoveryDir.deleteSync(recursive: true);

        // Create backup containing an imported comic source.
        File('${srcDir.path}/from_backup.data')
            .writeAsStringSync('{"token":"backup"}');
        final backupPath = '${libDir.path}/m9-internal-ok.picadata';
        await exportDataToFile(false, backupPath);

        // Put distinct precious local login data in comic_source.
        File('${srcDir.path}/from_backup.data').deleteSync();
        File('${srcDir.path}/local_account.data')
            .writeAsStringSync('{"account":["me","secret"]}');

        final ok = await IOOverrides.runWithIOOverrides(
          () => importData(backupPath, true),
          _FailImportSourcesOverrides(failRollbackRename: false),
        );

        expect(ok, isFalse);
        expect(importMessage, isNull);
        expect(recoveryDir.existsSync(), isFalse);
        expect(File('${srcDir.path}/local_account.data').existsSync(), isTrue);
        expect(
          File('${srcDir.path}/local_account.data').readAsStringSync(),
          '{"account":["me","secret"]}',
        );
      },
    );

    test(
      'must-fix: when _importSources fails to move backup sources in AND fails to rename old_sources back, original comic_source must be preserved instead of deleted by finally',
      () async {
        final srcDir = Directory('${App.dataPath}/comic_source');
        if (srcDir.existsSync()) srcDir.deleteSync(recursive: true);
        srcDir.createSync(recursive: true);
        final recoveryDir = Directory('${App.dataPath}/import_recovery');
        if (recoveryDir.existsSync()) recoveryDir.deleteSync(recursive: true);

        // Create backup containing an imported comic source.
        File('${srcDir.path}/from_backup.data')
            .writeAsStringSync('{"token":"backup"}');
        final backupPath = '${libDir.path}/m9-internal-fail.picadata';
        await exportDataToFile(false, backupPath);

        // Put distinct precious local login data in comic_source.
        File('${srcDir.path}/from_backup.data').deleteSync();
        File('${srcDir.path}/local_account.data')
            .writeAsStringSync('{"account":["me","secret"]}');

        // 1. Live comic_source is moved to staging/old_sources (succeeds).
        // 2. Moving staging/comic_source -> live comic_source fails.
        // 3. Internal rollback staging/old_sources -> live comic_source ALSO fails.
        // Because _importSources throws before returning undoSources, importBackup's
        // catch sees sourcesUndoFailed == false and finally deletes staging/old_sources.
        final ok = await IOOverrides.runWithIOOverrides(
          () => importData(backupPath, true),
          _FailImportSourcesOverrides(failRollbackRename: true),
        );

        expect(ok, isFalse);
        final surviving = Directory(App.dataPath)
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .where((f) => f.path.endsWith('local_account.data'))
            .toList();
        expect(
          surviving,
          isNotEmpty,
          reason:
              'original comic_source moved to staging/old_sources must be preserved (e.g. in import_recovery) instead of permanently deleted by finally when internal rollback throws',
        );
        expect(
          surviving.first.readAsStringSync(),
          '{"account":["me","secret"]}',
        );
        expect(
          importMessage,
          isNotNull,
          reason:
              'user must be told where the preserved original sources were saved when rollback fails',
        );
      },
    );
  });

  group(
      '5d5d37bc follow-up: automatic sync while reader is open must not permanently lose or clobber remote settings',
      () {
    late FakeWebdav server;
    late Directory libDir;
    late String savedSettings45;
    late String savedSettings46;
    late String savedSettings91;
    late String savedSettings32;

    setUp(() async {
      savedSettings45 = appdata.settings[45];
      savedSettings46 = appdata.settings[46];
      savedSettings91 = appdata.settings[91];
      savedSettings32 = appdata.settings[32];
      Webdav.reset();
      manager.dispose();
      await manager.idle;
      libDir = root.createTempSync('review-5d5d-lib-');
      appdata.settings[22] = libDir.path;
      await manager.init();
      server = FakeWebdav();
      await server.start();
    });

    tearDown(() async {
      await Webdav.idle;
      for (final reader in StateController.findAll<ComicReadingPageLogic>()) {
        reader.close();
      }
      while (StateController.findOrNull<ComicReadingPageLogic>() != null) {
        StateController.remove<ComicReadingPageLogic>();
      }
      appdata.settings[45] = savedSettings45;
      appdata.settings[46] = savedSettings46;
      appdata.settings[91] = savedSettings91;
      appdata.settings[32] = savedSettings32;
      await appdata.writeData(false);
      Webdav.reset();
      await server.stop();
      manager.dispose();
      await manager.idle;
      if (libDir.existsSync()) libDir.deleteSync(recursive: true);
    });

    Future<List<int>> buildRemoteBackup({
      required int version,
      required String autoScrollSpeed,
      required String darkMode,
    }) async {
      final prevSpeed = appdata.settings[91];
      final prevDark = appdata.settings[32];
      final prevVer = appdata.settings[46];
      final prevConfig = appdata.settings[45];
      try {
        appdata.settings[91] = autoScrollSpeed;
        appdata.settings[32] = darkMode;
        appdata.settings[46] = '$version';
        final out = '${libDir.path}/remote-$version.picadata';
        await exportDataToFile(false, out, version: version);
        return File(out).readAsBytesSync();
      } finally {
        appdata.settings[91] = prevSpeed;
        appdata.settings[32] = prevDark;
        appdata.settings[46] = prevVer;
        appdata.settings[45] = prevConfig;
      }
    }

    test(
      'baseline: when no reader is open, automatic sync applies newer remote settings',
      () async {
        final v1 = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final v2 = v1 + 300;
        final remoteBytes = await buildRemoteBackup(
          version: v2,
          autoScrollSpeed: '240',
          darkMode: '2',
        );
        server.files['/$v2.picadata'] = remoteBytes;

        appdata.settings[45] = '${server.url};u;p;/';
        appdata.settings[46] = '$v1';
        appdata.settings[91] = '120';
        appdata.settings[32] = '0';
        await appdata.writeData(false);

        expect(await Webdav.downloadData(), isTrue, reason: '${Webdav.problem}');
        expect(appdata.settings[91], '240');
        expect(appdata.settings[32], '2');
      },
    );

    test(
      'must-fix: after syncing with reader open, closing the reader and syncing again must still apply the deferred remote settings instead of skipping them forever',
      () async {
        final v1 = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final v2 = v1 + 300;
        final remoteBytes = await buildRemoteBackup(
          version: v2,
          autoScrollSpeed: '240',
          darkMode: '2',
        );
        server.files['/$v2.picadata'] = remoteBytes;

        appdata.settings[45] = '${server.url};u;p;/';
        appdata.settings[46] = '$v1';
        appdata.settings[91] = '120';
        appdata.settings[32] = '0';
        await appdata.writeData(false);

        // Open a reader so hasOpenReader == true during automatic sync.
        final reader = ComicReadingPageLogic(
          1,
          PicacgReadingData('Open Comic', 'open-comic', ['Ep 1']),
          1,
          () {},
        );
        StateController.put(reader);

        // 1. Only what would disturb the open reader is kept, see the tests of
        // both features together. Everything else is applied.
        expect(await Webdav.downloadData(), isTrue, reason: '${Webdav.problem}');
        expect(appdata.settings[91], '240');
        expect(appdata.settings[32], '2');

        // 2. Close reader and sync again: the newer remote settings from v2
        // must not have been permanently marked seen and skipped forever.
        reader.close();
        StateController.remove<ComicReadingPageLogic>();

        expect(await Webdav.downloadData(), isTrue, reason: '${Webdav.problem}');
        expect(
          appdata.settings[91],
          '240',
          reason:
              'v2 backup was marked seen while reader skipped settings, so closing reader and syncing again permanently loses device B settings',
        );
        expect(appdata.settings[32], '2');
      },
    );
  });

  group(
      '9e4c32f5 follow-up: !newer merge must not turn an unfinished null-finished row into isFinished',
      () {
    setUp(() {
      HistoryManager().clearHistory();
    });

    tearDown(() {
      HistoryManager().clearHistory();
    });

    void insertLegacyRow({
      required String target,
      required DateTime time,
      required int ep,
      required int page,
      required String readEpisode,
      required int maxPage,
    }) {
      final db = sqlite3.open('${App.dataPath}/history.db');
      try {
        db.execute(
          '''
          INSERT OR REPLACE INTO history
            (target, title, subtitle, cover, time, type, ep, page, readEpisode, max_page, finished)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL);
          ''',
          [
            target,
            'Two Chapter Comic',
            '',
            '',
            time.millisecondsSinceEpoch,
            0,
            ep,
            page,
            readEpisode,
            maxPage,
          ],
        );
      } finally {
        db.dispose();
      }
      HistoryManager().updateCache();
    }

    test(
      'baseline: newer remote unfinished tall last page propagates finished=0 onto a null-finished row',
      () {
        const target = 'review-9e4c-baseline';
        final t1 = DateTime.now().subtract(const Duration(minutes: 10));
        final t2 = DateTime.now().subtract(const Duration(minutes: 5));
        insertLegacyRow(
          target: target,
          time: t1,
          ep: 0,
          page: 0,
          readEpisode: '1',
          maxPage: 5,
        );

        final remote = History(
          HistoryType.picacg,
          t2,
          'Two Chapter Comic',
          '',
          '',
          2,
          5,
          target,
          {1, 2},
          5,
        )..finished = false;

        HistoryManager().mergeBackup(
          [HistoryManager.toRow(remote)],
          const [],
          clock: {target: t2.millisecondsSinceEpoch},
        );

        final merged = HistoryManager().findSync(target)!;
        expect(merged.finished, isFalse);
        expect(merged.isFinished(2), isFalse);
      },
    );

    test(
      'must-fix: older remote unfinished chapter-2 read merged via !newer must not make local ch1-p1 null-finished row report isFinished(2) == true',
      () {
        const target = 'review-9e4c-not-newer';
        // Local legacy row read only ch1 p1 (ep=0, page=0, readEpisode={1}, finished=NULL),
        // with a timestamp slightly ahead of remote's tick (e.g. clock skew before upgrade).
        final tLocal = DateTime.now().add(const Duration(minutes: 10));
        final tRemote = DateTime.now().subtract(const Duration(minutes: 5));
        insertLegacyRow(
          target: target,
          time: tLocal,
          ep: 0,
          page: 0,
          readEpisode: '1',
          maxPage: 5,
        );
        expect(HistoryManager().findSync(target)!.isFinished(2), isFalse);

        // Remote read only ch2 p1 (not finished at all, explicitly finished=0).
        final remote = History(
          HistoryType.picacg,
          tRemote,
          'Two Chapter Comic',
          '',
          '',
          2,
          1,
          target,
          {1, 2},
          5,
        )..finished = false;

        HistoryManager().mergeBackup(
          [HistoryManager.toRow(remote)],
          const [],
          clock: {target: tRemote.millisecondsSinceEpoch},
        );

        final merged = HistoryManager().findSync(target)!;
        expect(merged.readEpisode, {1, 2});
        expect(
          merged.isFinished(2),
          isFalse,
          reason:
              'neither device finished chapter 2; merging readEpisode in the !newer branch while leaving finished=NULL must not flip isFinished(2) to true',
        );
      },
    );
  });
}

final class _FailImportSourcesOverrides extends IOOverrides {
  _FailImportSourcesOverrides({required this.failRollbackRename});

  final bool failRollbackRename;

  String _norm(String p) => p.replaceAll('\\', '/');

  @override
  Directory createDirectory(String path) {
    final dir = super.createDirectory(path);
    final norm = _norm(path);
    if (norm.contains('/import_staging/') && norm.endsWith('/comic_source')) {
      return _FailRenameDirectory(dir, failTargetEndsWith: '/comic_source');
    }
    if (failRollbackRename &&
        norm.contains('/import_staging/') &&
        norm.endsWith('/old_sources')) {
      return _FailRenameDirectory(dir, failTargetEndsWith: '/comic_source');
    }
    return dir;
  }
}

class _FailRenameDirectory implements Directory {
  _FailRenameDirectory(this._inner, {required this.failTargetEndsWith});

  final Directory _inner;
  final String failTargetEndsWith;

  @override
  String get path => _inner.path;

  @override
  Uri get uri => _inner.uri;

  @override
  bool existsSync() => _inner.existsSync();

  @override
  Directory renameSync(String newPath) {
    if (newPath.replaceAll('\\', '/').endsWith(failTargetEndsWith)) {
      throw FileSystemException('Simulated rename failure', newPath);
    }
    return _inner.renameSync(newPath);
  }

  @override
  void createSync({bool recursive = false}) =>
      _inner.createSync(recursive: recursive);

  @override
  void deleteSync({bool recursive = false}) =>
      _inner.deleteSync(recursive: recursive);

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
