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
import 'package:pica_comic/tools/io_tools.dart';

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
