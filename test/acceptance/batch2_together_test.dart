import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';
import 'sync_harness.dart' hide png, emptyZip;

const _kSourceKey = 'batch2together';

/// Cross-feature acceptance tests combining Batch 2 features:
/// 1) Smooth auto-scroll (`settings[91]`)
/// 2) Up-next / NextBookView after finishing (`settings[92]`, `history.finished`)
/// 3) Cross-device resume & sync (`read_clock`, `favorite_clock`, WebDAV)
void main() {
  final h = ReaderTestHarness();
  late ExtendedFakeWebdav server;
  late TwoDeviceCluster cluster;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await h.setUpAll();
    HttpOverrides.global = null;
    SingleInstanceCookieJar('${h.root.path}/cookies.db');
    Directory('${h.root.path}/comic_source').createSync(recursive: true);
    appdata.settings[82] = '000000000000';
    try {
      await JsEngine().init();
    } catch (_) {}
  });

  setUp(() async {
    HttpOverrides.global = null;
    server = ExtendedFakeWebdav();
    await server.start();
    cluster = await TwoDeviceCluster.create();
    Webdav.importer = null;
    Webdav.exporter = (version) => exportDataToFile(
          false,
          '${cluster.workspace.path}/sync-$version.picadata',
          version: version,
          merged: {...Webdav.state.seen, ...Webdav.state.own},
        );
    h.resetSettings();
    appdata.settings[91] = '120';
    appdata.settings[92] = '1';
  });

  tearDown(() async {
    ComicSource.sources.removeWhere((s) => s.key == _kSourceKey);
    while (StateController.findOrNull<ComicReadingPageLogic>() != null) {
      StateController.find<ComicReadingPageLogic>()
        ..close()
        ..dispose();
    }
    await cluster.dispose();
    await server.stop();
  });

  tearDownAll(() async {
    SingleInstanceCookieJar.instance?.dispose();
    await h.tearDownAll();
  });

  Future<T> onA<T>(Future<T> Function() run) => cluster.on(cluster.deviceA, () {
        appdata.settings[45] = server.config;
        return run();
      });

  Future<T> onB<T>(Future<T> Function() run) => cluster.on(cluster.deviceB, () {
        appdata.settings[45] = server.config;
        return run();
      });

  // =========================================================================
  // 1. Settings indices, defaults, and old-backup import compatibility
  // =========================================================================
  group('1. settings slots and old backup import', () {
    test('batch 2 settings occupy distinct indices with expected defaults', () {
      final fresh = Appdata();
      expect(fresh.settings.length, 93);
      expect(fresh.settings[45], ''); // webdav config
      expect(fresh.settings[46], '0'); // webdav version
      expect(fresh.settings[90], '1'); // batch 1: auto next chapter
      expect(fresh.settings[91], '120'); // batch 2: auto-scroll speed
      expect(fresh.settings[92], '1'); // batch 2: show next book page
    });

    test('importing old backup without [91]/[92] keeps local values and new backup restores both',
        skip: zipMissing, () async {
      late String oldBackupPath;
      late String newBackupPath;

      await onA(() async {
        appdata.settings[90] = '0';
        appdata.settings[91] = '300';
        appdata.settings[92] = '0';
        await appdata.writeData(false);

        final rawNew = await Webdav.exclusive(() => exportDataToFile(
              false,
              '${cluster.workspace.path}/item1-new.picadata',
              version: 200,
            ));
        newBackupPath = rawNew;

        // Build an old backup whose settings array stops at [90] (length 91).
        final oldBytes = await repackZip(
          cluster.workspace,
          File(rawNew).readAsBytesSync(),
          (dir) {
            final appdataFile = File('${dir.path}/appdata');
            final map =
                jsonDecode(appdataFile.readAsStringSync()) as Map<String, dynamic>;
            final list = List<String>.from(map['settings'] as List);
            map['settings'] = list.sublist(0, 91);
            map['settings'][46] = '100';
            appdataFile.writeAsStringSync(jsonEncode(map));
          },
        );
        oldBackupPath = '${cluster.workspace.path}/item1-old.picadata';
        File(oldBackupPath).writeAsBytesSync(oldBytes);
      });

      await onB(() async {
        // Fresh defaults before old backup import.
        expect(appdata.settings[91], '120');
        expect(appdata.settings[92], '1');

        await Webdav.exclusive(() => importBackup(oldBackupPath, manual: true));
        // Batch 1 setting [90] is imported, while [91] & [92] retain defaults.
        expect(appdata.settings[90], '0');
        expect(appdata.settings[91], '120');
        expect(appdata.settings[92], '1');
        expect(autoScrollSpeed, 120);
        expect(showNextBookPage, isTrue);

        // Customize [91] & [92], then import old backup again: still not clobbered.
        appdata.settings[91] = '260';
        appdata.settings[92] = '0';
        await appdata.writeData(false);
        await Webdav.exclusive(() => importBackup(oldBackupPath, manual: true));
        expect(appdata.settings[91], '260');
        expect(appdata.settings[92], '0');

        // Importing a new backup restores [91] and [92] independently.
        await Webdav.exclusive(() => importBackup(newBackupPath, manual: true));
        expect(appdata.settings[91], '300');
        expect(appdata.settings[92], '0');
        expect(autoScrollSpeed, 300);
        expect(showNextBookPage, isFalse);
      });
    });
  });
}
