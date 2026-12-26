import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:webdav_client/webdav_client.dart' as dav;

import 'sync_harness.dart';

void main() {
  late Directory root;
  late ExtendedFakeWebdav server;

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
    server = ExtendedFakeWebdav();
    await server.start();
    resetSync();
    Webdav.importer = null;
    Webdav.exporter = (version) => exportDataToFile(
        false, '${root.path}/sync-$version.picadata',
        version: version, merged: {...Webdav.state.seen, ...Webdav.state.own});
    appdata.settings[45] = '';
    appdata.settings[46] = '0';
  });

  tearDown(() async {
    appdata.settings[45] = '';
    await Webdav.idle;
    await server.stop();
  });

  tearDownAll(() {
    SingleInstanceCookieJar.instance?.dispose();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Open SQLite handles may remain in root.
    }
  });

  group('WebDAV publish & pull fault acceptance', () {
    test(
        'P11: two devices publishing in the same second get 1 success and 1 conflict without overwrite',
        () async {
      const ts = 1700000000;
      final barrier = Completer<void>();
      var ready = 0;

      Future<(bool, int)> runDevice(String id, List<int> payload) async {
        final state = SyncState(File('${root.path}/p11-$id.json'))
          ..select('p11');
        final api = WebdavBackups(dav.newClient(server.url), '/', state);
        try {
          final (version, _) = await api.publish(ts, (v) async {
            final f = File('${root.path}/p11-$id-$v.zip')
              ..writeAsBytesSync(payload);
            addTearDown(() {
              if (f.existsSync()) f.deleteSync();
            });
            if (++ready == 2) barrier.complete();
            await barrier.future;
            return f.path;
          });
          return (true, version);
        } catch (_) {
          return (false, 0);
        } finally {
          final sf = File('${root.path}/p11-$id.json');
          if (sf.existsSync()) sf.deleteSync();
        }
      }

      // Valid distinct ZIPs (emptyZip with 1-byte vs 2-byte comment).
      final zipA = <int>[...emptyZip.sublist(0, 20), 1, 0, 0x41];
      final zipB = <int>[...emptyZip.sublist(0, 20), 2, 0, 0x42, 0x42];

      final results = await Future.wait([
        runDevice('A', zipA),
        runDevice('B', zipB),
      ]);
      expect(results.where((r) => r.$1).length, 1);
      expect(results.where((r) => !r.$1).length, 1);
      final published =
          server.files.keys.where((k) => k.endsWith('.picadata')).toList();
      expect(published, ['/$ts.picadata']);
      final stored = server.files['/$ts.picadata']!;
      expect(listEquals(stored, zipA) || listEquals(stored, zipB), isTrue);

      // Losing device retries and publishes to ts + 1 without overwriting ts.
      final retryState = SyncState(File('${root.path}/p11-retry.json'))
        ..select('p11');
      addTearDown(() {
        final f = File('${root.path}/p11-retry.json');
        if (f.existsSync()) f.deleteSync();
      });
      final retryApi =
          WebdavBackups(dav.newClient(server.url), '/', retryState);
      final (nextVer, _) = await retryApi.publish(ts, (v) async {
        final f = File('${root.path}/p11-retry-$v.zip')
          ..writeAsBytesSync(listEquals(stored, zipA) ? zipB : zipA);
        addTearDown(() {
          if (f.existsSync()) f.deleteSync();
        });
        return f.path;
      });
      expect(nextVer, ts + 1);
      expect(server.files['/$ts.picadata'], stored);
      expect(server.files['/${ts + 1}.picadata'], isNotNull);
    });

    test(
        'mid-PUT TCP reset keeps previous backup intact, flags pending, and recovers',
        () async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final existingKey = '/${now - 30}.picadata';
      final existingBytes = Uint8List.fromList(emptyZip);
      server.files[existingKey] = existingBytes;
      appdata.settings[45] = server.config;
      appdata.settings[46] = '${now - 30}';
      Webdav.importer = (_) async => true;
      Webdav.exporter = (v) async {
        final f = File('${root.path}/put-drop-$v.zip')
          ..writeAsBytesSync(emptyZip);
        addTearDown(() {
          if (f.existsSync()) f.deleteSync();
        });
        return f.path;
      };

      // First mark existing as seen so upload attempts PUT directly.
      expect(await Webdav.downloadData(), isTrue);

      // Fault: TCP socket reset mid-PUT.
      server.extraFailure = 'drop_put';
      expect(await Webdav.uploadData(), isFalse);
      expect(server.files[existingKey], existingBytes);
      expect(
        server.files.keys.where((k) => k.endsWith('.picadata')),
        [existingKey],
      );
      expect(appdata.settings[46], '${now - 30}');
      expect(Webdav.state.pending, isTrue);

      // Recovery: network restored, upload succeeds cleanly.
      server.extraFailure = '';
      expect(await Webdav.uploadData(), isTrue);
      expect(Webdav.state.pending, isFalse);
      expect(
        server.files.keys.where((k) => k.endsWith('.picadata')).length,
        2,
      );
      expect(server.files[existingKey], existingBytes);
    });

    test(
        'mid-GET chunked disconnect when server omits file size must fail and not permanently mark damaged or fall back to older backup',
        () async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final olderKey = '/${now - 60}.picadata';
      final newerKey = '/$now.picadata';

      // Build two distinct real backups.
      HistoryManager().addHistory(makeHistory('chunk-older', page: 2));
      final oldPath = await exportDataToFile(
          false, '${root.path}/chunk-old.picadata',
          version: now - 60);
      addTearDown(() => File(oldPath).deleteSync());
      HistoryManager().remove('chunk-older');

      HistoryManager().addHistory(makeHistory('chunk-newer', page: 9));
      final newPath = await exportDataToFile(
          false, '${root.path}/chunk-new.picadata',
          version: now);
      addTearDown(() => File(newPath).deleteSync());
      HistoryManager().remove('chunk-newer');

      server.sizes = false;
      server.files[olderKey] = File(oldPath).readAsBytesSync();
      server.files[newerKey] = File(newPath).readAsBytesSync();
      appdata.settings[45] = server.config;

      // Fault: chunked GET drops TCP mid-transfer without Content-Length.
      server.extraFailure = 'drop_get_chunked';
      final failedPull = await Webdav.downloadData();
      expect(
        failedPull,
        isFalse,
        reason:
            'A mid-GET TCP drop with unknown size must fail, not silently fall back to an older backup',
      );
      expect(
        HistoryManager().findSync('chunk-older'),
        isNull,
        reason: 'Must not silently merge older backup on transient GET drop',
      );

      // Recovery: connection restored -> next pull MUST fetch the newer backup
      // (it must NOT have been cached as permanently damaged).
      server.extraFailure = '';
      expect(await Webdav.downloadData(), isTrue);
      expect(
        HistoryManager().findSync('chunk-newer')?.page,
        9,
        reason:
            'Transient mid-GET disconnect must not blacklist a healthy backup',
      );
      HistoryManager().remove('chunk-older');
      HistoryManager().remove('chunk-newer');
    }, skip: zipMissing);

    test(
        'corrupt MOVE keeps previous backup and subsequent upload + pull recover cleanly',
        () async {
      appdata.settings[45] = server.config;
      HistoryManager().addHistory(makeHistory('before-corrupt', page: 3));
      expect(await Webdav.uploadData(), isTrue);
      final firstKey = server.files.keys.single;
      final firstBytes = Uint8List.fromList(server.files[firstKey]!);

      // Fault: server corrupts uploaded bytes during MOVE (same length!).
      server.failure = 'corrupt';
      HistoryManager().addHistory(makeHistory('during-corrupt', page: 4));
      expect(await Webdav.uploadData(), isFalse);
      expect(server.files[firstKey], firstBytes);

      // Recovery: server healthy again -> next upload picks a higher version and succeeds.
      server.failure = '';
      expect(await Webdav.uploadData(), isTrue);
      final newestKey = '/${appdata.settings[46]}.picadata';
      expect(server.files.containsKey(newestKey), isTrue);

      // Fresh device pulling recovers all good data cleanly.
      HistoryManager().remove('before-corrupt');
      HistoryManager().remove('during-corrupt');
      resetSync();
      appdata.settings[46] = '0';
      expect(await Webdav.downloadData(), isTrue);
      expect(HistoryManager().findSync('before-corrupt')?.page, 3);
      expect(HistoryManager().findSync('during-corrupt')?.page, 4);
      HistoryManager().remove('before-corrupt');
      HistoryManager().remove('during-corrupt');
    }, skip: zipMissing);

    test(
        'clock skew: device hours behind or 2 days behind still merges and publishes strictly newer version',
        () async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final aheadVersion = now + 6 * 3600; // Device B is 6 hours fast!
      final behindVersion = now - 2 * 86400; // Device C is 2 days slow!

      HistoryManager().addHistory(makeHistory('ahead-book', page: 5));
      final aheadPath = await exportDataToFile(
          false, '${root.path}/ahead.picadata',
          version: aheadVersion);
      addTearDown(() => File(aheadPath).deleteSync());
      HistoryManager().remove('ahead-book');

      HistoryManager().addHistory(makeHistory('behind-book', page: 6));
      final behindPath = await exportDataToFile(
          false, '${root.path}/behind.picadata',
          version: behindVersion);
      addTearDown(() => File(behindPath).deleteSync());
      HistoryManager().remove('behind-book');

      // Step 1: Device A syncs Device B's +6h backup.
      server.files['/$aheadVersion.picadata'] = File(aheadPath).readAsBytesSync();
      appdata.settings[45] = server.config;
      expect(await Webdav.downloadData(), isTrue);
      expect(HistoryManager().findSync('ahead-book')?.page, 5);
      // getWeekData must not crash on future timestamps.
      expect(HistoryManager().getWeekData(7), hasLength(7));

      // Step 2: Device A uploads -> version MUST be strictly > aheadVersion!
      expect(await Webdav.uploadData(), isTrue);
      final uploadedVer = int.parse(appdata.settings[46]);
      expect(uploadedVer, greaterThan(aheadVersion));
      expect(server.files['/$aheadVersion.picadata'], isNotNull);

      // Step 3: After firstSync is done, Device C (clock 2 days behind!) uploads.
      // Device A MUST still merge it (must NOT defer it as >24h old!).
      server.files['/$behindVersion.picadata'] =
          File(behindPath).readAsBytesSync();
      expect(await Webdav.downloadData(), isTrue);
      expect(HistoryManager().findSync('behind-book')?.page, 6);

      HistoryManager().remove('ahead-book');
      HistoryManager().remove('behind-book');
    }, skip: zipMissing);

    test(
        'server without size or ETag still verifies uploads and refuses unsafe prune',
        () async {
      server.sizes = false;
      server.tags = false;
      appdata.settings[45] = server.config;

      HistoryManager().addHistory(makeHistory('no-meta-1', page: 1));
      expect(await Webdav.uploadData(), isTrue);
      HistoryManager().addHistory(makeHistory('no-meta-2', page: 2));
      expect(await Webdav.uploadData(), isTrue);

      // Without ETag/mTime, prune must not delete earlier backups.
      expect(
        server.files.keys.where((k) => k.endsWith('.picadata')).length,
        2,
      );
      expect(server.requests.where((r) => r.startsWith('DELETE')), isEmpty);
      HistoryManager().remove('no-meta-1');
      HistoryManager().remove('no-meta-2');
    }, skip: zipMissing);

    test(
        'case-only comic_source script difference does not lose local script when additive sync merges',
        () async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final sourceDir = Directory('${root.path}/comic_source');
      final remoteScript = File('${sourceDir.path}/MySource.js')
        ..writeAsStringSync('// remote script v1');
      final backupPath = await exportDataToFile(
          false, '${root.path}/case-src.picadata',
          version: now - 5);
      addTearDown(() => File(backupPath).deleteSync());
      remoteScript.deleteSync();

      // Local device has newer settings version and local lowercase script.
      final localScript = File('${sourceDir.path}/mysource.js')
        ..writeAsStringSync('// local script v2');
      addTearDown(() {
        if (localScript.existsSync()) localScript.deleteSync();
      });

      server.files['/${now - 5}.picadata'] = File(backupPath).readAsBytesSync();
      appdata.settings[45] = server.config;
      appdata.settings[46] = '$now'; // newer local settings -> additive _importSources

      expect(await Webdav.downloadData(), isTrue);
      // On Windows case-insensitive FS, _exists detects mysource.js and keeps local content.
      expect(localScript.readAsStringSync(), '// local script v2');
    }, skip: !Platform.isWindows || zipMissing != null);
  });

  group('Two real devices taking turns uploading (isolated data dirs)',
      skip: zipMissing, () {
    late TwoDeviceCluster cluster;

    setUp(() async {
      cluster = await TwoDeviceCluster.create();
    });

    tearDown(() async {
      await cluster.dispose();
    });

    test(
        'Device A and Device B alternate uploads and concurrent offline edits with zero data loss',
        () async {
      // Configure both devices with the same WebDAV server.
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = server.config;
        HistoryManager().addHistory(makeHistory('book-a1', page: 4));
        LocalFavoritesManager().createFolder('Shelf');
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-a1'));
        appdata.favoriteTags.add('tag-a1');
        expect(await Webdav.uploadData(), isTrue);
      });

      // Device B pulls A's data, adds its own data, and uploads.
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = server.config;
        expect(await Webdav.downloadData(), isTrue);
        expect(HistoryManager().findSync('book-a1')?.page, 4);
        expect(LocalFavoritesManager().comicExists('Shelf', 'fav-a1', 0), isTrue);

        HistoryManager().addHistory(makeHistory('book-b1', page: 7));
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-b1'));
        appdata.favoriteTags.add('tag-b1');
        expect(await Webdav.uploadData(), isTrue);
      });

      // Concurrent offline edits: A adds book-a2 while offline; B adds book-b2 and uploads.
      server.failure = 'offline';
      await cluster.on(cluster.deviceA, () async {
        HistoryManager().addHistory(makeHistory('book-a2', page: 2));
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-a2'));
      });
      server.failure = '';
      await cluster.on(cluster.deviceB, () async {
        HistoryManager().addHistory(makeHistory('book-b2', page: 9));
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-b2'));
        expect(await Webdav.uploadData(), isTrue);
      });

      // A comes online: auto-upload merges B's backup first, then publishes merged snapshot.
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.uploadData(), isTrue);
      });

      // B pulls A's merged snapshot.
      await cluster.on(cluster.deviceB, () async {
        expect(await Webdav.downloadData(), isTrue);
      });

      // Verify directly against BOTH devices' independent SQLite databases!
      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        expect(slot.readHistoryRow('book-a1')?['page'], 4, reason: slot.name);
        expect(slot.readHistoryRow('book-b1')?['page'], 7, reason: slot.name);
        expect(slot.readHistoryRow('book-a2')?['page'], 2, reason: slot.name);
        expect(slot.readHistoryRow('book-b2')?['page'], 9, reason: slot.name);
        expect(
          slot.listFavoritesInDb('Shelf'),
          unorderedEquals(['fav-a1', 'fav-b1', 'fav-a2', 'fav-b2']),
          reason: slot.name,
        );
      }
    });

    test(
        'old-version client deleting Device A backup and uploading /picadata triggers re-upload without loss',
        () async {
      // Device A uploads its data.
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = server.config;
        HistoryManager().addHistory(makeHistory('from-a', page: 5));
        expect(await Webdav.uploadData(), isTrue);
      });

      // Old-version Device B deletes A's backup and writes unversioned /picadata.
      await cluster.on(cluster.deviceB, () async {
        HistoryManager().addHistory(makeHistory('from-old-b', page: 3));
        final oldPath = await exportDataToFile(
            false, '${cluster.workspace.path}/old-b.picadata');
        server.files
          ..clear()
          ..['/picadata'] = File(oldPath).readAsBytesSync();
      });

      // Device A pulls: merges old-B's data AND detects lostUpload -> pending = true!
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isTrue);
        expect(Webdav.state.pending, isTrue);
        expect(await Webdav.uploadData(), isTrue);
      });

      // Verify Device A has BOTH comics AND cloud now has a backup containing both.
      expect(cluster.deviceA.readHistoryRow('from-a')?['page'], 5);
      expect(cluster.deviceA.readHistoryRow('from-old-b')?['page'], 3);
      expect(
        server.files.keys.where((k) => k.endsWith('.picadata')).length,
        1,
      );
    });
  });
}
