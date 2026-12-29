import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';
import 'package:webdav_client/webdav_client.dart' as dav;

import 'fake_webdav.dart';

void main() {
  late Directory root;
  late FakeWebdav server;
  late WebdavBackups backups;
  late SyncState state;
  const now = 1700000000;
  const old = '/$now.picadata';
  const next = '/1700000001.picadata';
  final zip = emptyZip;
  late PullResult result;

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
  });
  setUp(() async {
    server = FakeWebdav();
    await server.start();
    server.files[old] = zip;
    resetSync();
    state = SyncState(File('${root.path}/state.json'))..select('test');
    backups = WebdavBackups(dav.newClient(server.url), '/', state);
  });
  tearDown(() async {
    appdata.settings[45] = '';
    final file = File('${root.path}/state.json');
    if (file.existsSync()) file.deleteSync();
    await server.stop();
  });
  tearDownAll(() => root.deleteSync(recursive: true));

  Future<String> export(int version) async {
    return (File('${root.path}/export')..writeAsBytesSync(zip)).path;
  }

  /// The names of the backups that were imported.
  Future<List<String>> download(
      {bool restore = false, bool older = false}) async {
    final imported = <String>[];
    result = await backups.pull((path) async {
      if (!listEquals(File(path).readAsBytesSync(), zip)) {
        throw const FormatException('Damaged');
      }
      imported.add(server.requests.last);
      return {};
    }, restore: restore, older: older, local: '${root.path}/download');
    return imported;
  }

  group('publish', () {
    for (final mode in ['put', 'short', 'move', 'conflict', 'verify']) {
      test('failed $mode keeps the previous backup', () async {
        server.failure = mode;
        await expectLater(backups.publish(now, export), throwsA(anything));
        expect(server.files[old], zip);
        expect(server.requests.where((r) => r.startsWith('DELETE')), isEmpty);
        if (mode != 'verify') {
          expect(server.files.containsKey(next), isFalse);
          expect(server.files.keys.any((k) => k.endsWith('.part')), isTrue);
          expect(await download(), ['GET $old']);
          // The own unfinished upload is removed once a complete one exists.
          server.failure = '';
          await backups.publish(now, export);
          expect(server.files, {old: zip, next: zip});
        }
      });
    }

    test('an incomplete export is not uploaded', () async {
      await expectLater(
          backups.publish(now, (_) async {
            final file = File('${root.path}/export');
            file.writeAsBytesSync(zip.sublist(0, 20));
            return file.path;
          }),
          throwsFormatException);
      expect(server.writes, isEmpty);
    });

    test('only replaces what this device uploaded on the same day', () async {
      final foreign = {
        old: zip,
        '/${now - 100000}.picadata': zip,
        '/1700000005.jpg': [1],
        '/1700000006.picadata.part': [2],
        '/upload-${now - 90000}-1.part': [3],
        '/upload-${now - 60}-1.part': [4],
      };
      server.files.addAll(foreign);
      server.directories.add('/upload-1-1.part');
      state.parts.add('upload-1-1.part');
      expect(await backups.publish(now, export), (now + 1, true));
      expect(server.files, {...foreign, next: zip});
      server.requests.clear();
      expect(await backups.publish(now, export), (now + 2, true));
      expect([for (final w in server.writes) w.split('-').first],
          ['PUT /upload', 'MOVE /upload', 'DELETE $next']);
      expect(server.files, {...foreign, '/1700000002.picadata': zip});
      expect(server.directories, ['/upload-1-1.part']);
      expect(await download(), contains('GET $old'));
      expect((await backups.publish(now, export)).$2, isFalse);
    });

    test('an own backup that was replaced since is kept', () async {
      server.files.clear();
      await backups.publish(now, export);
      final name = server.files.keys.single;
      server.files[name] = [...zip, 1];
      await backups.publish(now, export);
      expect(server.files[name], [...zip, 1]);
      // Also when it happens right before it would be deleted.
      final last = server.files.keys.last;
      server.onRequest = (request) {
        if (request == 'DELETE $last') server.files[last] = [2];
      };
      await backups.publish(now, export);
      expect(server.files[last], [2]);
    });

    for (final tags in [true, false]) {
      group('without the size of files${tags ? '' : ' or tags'}', () {
        setUp(() {
          server.sizes = false;
          server.tags = tags;
        });

        test('a complete backup is uploaded', () async {
          expect(await backups.publish(now, export), (now + 1, true));
          expect(server.files, {old: zip, next: zip});
          expect(await download(), ['GET $old']);
          expect((await backups.publish(now, export)).$2, isFalse);
        });

        test('an incomplete one does not get its name', () async {
          server.failure = 'short';
          await expectLater(
              backups.publish(now, export), throwsFormatException);
          expect(server.files.containsKey(next), isFalse);
          expect(server.requests.where((r) => r.startsWith('MOVE')), isEmpty);
          expect(server.files[old], zip);
        });

        test('damaged ones are skipped, others merged once', () async {
          server.files[next] = zip.sublist(0, 9);
          server.files['/1700000002.picadata'] = [];
          expect(await download(), ['GET $old']);
          expect(result, PullResult.ok);
          expect(backups.usedOlder, isTrue);
          expect(await download(), isEmpty);
        });
      });
    }

    test('content that the server damaged does not replace anything', () async {
      server.files.clear();
      await backups.publish(now, export);
      final good = server.files.keys.single;
      server.failure = 'corrupt';
      await expectLater(backups.publish(now, export), throwsFormatException);
      expect(server.files[good], zip);
    });

    test('losing the local state only keeps more files', () async {
      server.files.clear();
      await backups.publish(now, export);
      File('${root.path}/state.json').writeAsStringSync('{"own": 1');
      final fresh = SyncState(File('${root.path}/state.json'))..select('test');
      await WebdavBackups(dav.newClient(server.url), '/', fresh)
          .publish(now, export);
      expect(server.files, hasLength(2));
    });

    test('cleanup failure keeps both complete versions', () async {
      await backups.publish(now, export);
      server.failure = 'delete';
      await backups.publish(now, export);
      expect(server.files, hasLength(3));
    });
  });

  group('download', () {
    test('interrupted first sync preserves the same cutoff after restarting',
        () async {
      const ancient = '/1500000000.picadata';
      server.files[next] = zip;
      server.files[ancient] = zip;
      final expected = SyncState(File('${root.path}/reference.json'))
        ..select('test');
      final reference = WebdavBackups(dav.newClient(server.url), '/', expected);
      final once = <String>[];
      expect(await reference.pull((_) async {
        once.add(server.requests.last);
        return {};
      }, local: '${root.path}/reference'), PullResult.ok);

      final actual = <String>[];
      expect(await backups.pull((_) async {
        if (server.requests.last == 'GET $old') throw StateError('storage busy');
        actual.add(server.requests.last);
        return {};
      }, local: '${root.path}/download'), PullResult.failed);
      state = SyncState(state.file)..select('test');
      backups = WebdavBackups(dav.newClient(server.url), '/', state);
      actual.addAll(await download());
      expect(result, PullResult.ok);
      expect(once, ['GET $next', 'GET $old']);
      expect(actual, once);
      expect(state.seen, expected.seen);
      expect(state.deferred, expected.deferred);
      expect(await download(), isEmpty);
      expect(await download(older: true), ['GET $ancient']);
    });

    test('automatic merge stops at a local failure and retries newest first',
        () async {
      server.files[next] = zip;
      final attempts = <String>[];
      final outcome = await backups.pull((path) async {
        attempts.add(server.requests.last);
        if (attempts.length == 1) throw StateError('storage busy');
        return {};
      }, local: '${root.path}/download');
      expect(outcome, PullResult.failed);
      expect(attempts, ['GET $next']);
      expect(state.seen, isEmpty);
      expect(await download(), ['GET $next', 'GET $old']);
      expect(result, PullResult.ok);
    });

    test('a damaged backup is skipped for the previous complete one', () async {
      server.files[next] = zip.sublist(0, zip.length - 1);
      server.files['/1700000002.picadata'] = [];
      expect(await download(), ['GET $old']);
      expect(result, PullResult.ok);
      expect(backups.usedOlder, isTrue);
      expect(await download(restore: true), ['GET $old']);
      expect(result, PullResult.ok);
      // The next upload is newer than the damaged ones, which are kept.
      expect((await backups.publish(now, export)).$1, 1700000003);
      expect(server.files, hasLength(4));
      // They do not matter anymore.
      expect(await download(), isEmpty);
      expect(result, PullResult.ok);
    });

    test('a dropped connection is a failure, not an older backup', () async {
      server.files[next] = zip;
      server.failure = 'get';
      await expectLater(download(), throwsA(anything));
      expect(server.requests.last, 'GET $next');
      server.failure = '';
      expect(await download(), contains('GET $next'));
    });

    test('the name without a version works, other files do not', () async {
      server.files
        ..clear()
        ..['/picadata'] = zip
        ..['/123.partial'] = [1];
      expect(await download(), ['GET /picadata']);
    });

    test('nothing usable is not the same as nothing', () async {
      server.files[old] = [1];
      expect(await download(), isEmpty);
      expect(result, PullResult.damaged);
      server.files.clear();
      expect(await download(), isEmpty);
      expect(result, PullResult.empty);
    });

    test('merges everything that is new, once', () async {
      expect(await download(), ['GET $old']);
      expect(await download(), isEmpty);
      server.files['/1600000000.picadata'] = zip;
      server.files[next] = zip;
      expect(await download(), ['GET $next', 'GET /1600000000.picadata']);
      expect(await download(), isEmpty);
      expect(await download(restore: true), ['GET $next']);
    });

    test('first manual restore defers old history across automatic sync and restart',
        () async {
      const ancient = '/${now - 120 * 86400}.picadata';
      server.files[next] = zip;
      server.files[ancient] = zip;
      expect(await download(restore: true), ['GET $next']);
      state = SyncState(state.file)..select('test');
      backups = WebdavBackups(dav.newClient(server.url), '/', state);
      expect(await download(), ['GET $old']);
      expect(state.deferred.keys, [ancient.substring(1)]);
      expect(await download(), isEmpty);
      expect(await download(older: true), ['GET $ancient']);
      expect(state.deferred, isEmpty);
    });

    test('the first sync does not bring back years of history', () async {
      server.files['/1600000000.picadata'] = zip;
      server.files['/${now - 60}.picadata'] = zip;
      expect(await download(), ['GET $old', 'GET /${now - 60}.picadata']);
      expect(backups.newlyDeferred, 1);
      expect(await download(), isEmpty);
      expect(backups.newlyDeferred, 0);
      expect(server.files, hasLength(3));
      // Nothing says that its data was merged.
      expect(state.deferred.keys, ['1600000000.picadata']);
      expect(state.seen.keys, isNot(contains('1600000000.picadata')));
      final saved = SyncState(state.file)..select('test');
      expect(saved.deferred, state.deferred);
      expect(await download(older: true), ['GET /1600000000.picadata']);
      expect(state.deferred, isEmpty);
      expect(state.seen.keys, contains('1600000000.picadata'));
      expect(await download(older: true), isEmpty);
    });

    test('an older backup that can not be merged stays deferred', () async {
      server.files['/1600000000.picadata'] = [1];
      expect(await download(), ['GET $old']);
      expect(await download(older: true), isEmpty);
      expect(state.deferred.keys, ['1600000000.picadata']);
      // The only one that is left is used.
      server.files
        ..remove(old)
        ..['/1600000000.picadata'] = zip;
      expect(await download(), ['GET /1600000000.picadata']);
      expect(state.deferred, isEmpty);
    });

    test('a newer backup can contain an older one', () async {
      server.files['/1600000000.picadata'] = zip;
      await download();
      final merged = Map.of(state.deferred);
      server.files[next] = zip;
      await backups.pull((_) async => {'merged': merged},
          local: '${root.path}/download');
      expect(state.deferred, isEmpty);
      expect(state.seen.keys, contains('1600000000.picadata'));
    });

    test('a state without deferred backups can be read', () {
      state.file.writeAsStringSync('{"location":"","seen":{"a":"b"},'
          '"own":{},"parts":[],"pending":true}');
      final read = SyncState(state.file);
      expect(read.seen, {'a': 'b'});
      expect(read.deferred, isEmpty);
      expect(read.pending, isTrue);
    });
  });

  group('sync', () {
    late List<String> imported;

    setUp(() {
      imported = [];
      Webdav.exporter = export;
      Webdav.importer = (path) async {
        // What the settings in the newest backup would do.
        imported.add(server.requests.last);
        appdata.settings[46] = '${now + 1}';
        return true;
      };
      appdata.settings[45] = server.config;
      appdata.settings[46] = '$now';
    });

    test('works again after an outage with the same config', () async {
      server.failure = 'offline';
      expect(await Webdav.downloadData(), isFalse);
      server.failure = '';
      expect(await Webdav.downloadData(), isTrue);
      expect(appdata.settings[45] == server.config, isTrue);
      expect(imported, ['GET $old']);
    });

    test('merges a newer backup before replacing it', () async {
      server.files[next] = zip;
      server.failure = 'offline';
      expect(await Webdav.downloadData(), isFalse);
      expect(await Webdav.uploadData(), isFalse);
      server.failure = '';
      expect(await Webdav.uploadData(), isTrue);
      expect(imported, ['GET $next', 'GET $old']);
      expect(server.requests.indexOf('GET $next'),
          lessThan(server.requests.indexWhere((r) => r.startsWith('PUT'))));
      expect(int.parse(appdata.settings[46]), greaterThan(now + 1));
      expect(server.files.keys, contains('/${appdata.settings[46]}.picadata'));

      // Merged once, later changes are uploaded directly.
      expect(await Webdav.uploadData(), isTrue);
      expect(imported, hasLength(2));
    });

    test('never replaces a backup that could not be merged', () async {
      server.files[next] = zip;
      Webdav.importer = (_) async => false;
      expect(await Webdav.uploadData(), isFalse);
      expect(server.writes, isEmpty);
      // Unless the user chooses to upload.
      expect(await Webdav.uploadData(server.config), isTrue);
      expect(server.files.keys, containsAll([old, next]));
    });

    test('older backups do not cause more and more uploads', () async {
      server.files['/1600000000.picadata'] = zip;
      expect(await Webdav.uploadData(), isTrue);
      expect(syncProblem, contains('较早的备份未合并'));
      await Webdav.idle;
      expect(imported, ['GET $old']);
      expect(server.requests.where((r) => r.startsWith('PUT')), hasLength(1));
      expect(Webdav.state.deferred, hasLength(1));
    });

    testWidgets('older backups are shown and can be merged', (tester) async {
      server.files['/1600000000.picadata'] = zip;
      await tester.runAsync(Webdav.downloadData);
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const Scaffold(body: OlderBackups())));
      expect(find.text('未合并的较早备份: 1'), findsOneWidget);
      expect(find.text('合并'), findsOneWidget);
      await tester.runAsync(Webdav.mergeOlder);
      expect(imported, ['GET $old', 'GET /1600000000.picadata']);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const Scaffold(body: OlderBackups())));
      expect(find.byType(ListTile), findsNothing);
    });

    test('changes at the same time are uploaded once more, not each', () async {
      final results = [for (int i = 0; i < 5; i++) Webdav.uploadData()];
      expect(await Future.wait(results), everyElement(isTrue));
      expect(server.requests.where((r) => r.startsWith('PUT')), hasLength(1));
    });

    test('the log has neither the address nor the password', () async {
      LogManager.clear();
      server.failure = 'offline';
      await Webdav.uploadData();
      expect(LogManager.logs, hasLength(1));
      final log = LogManager.logs.single.content;
      expect(log, contains('503'));
      expect(log.contains('secret') || log.contains('127.0.0.1'), isFalse);
    });

    testWidgets('changes made offline are uploaded by the next sync',
        (tester) async {
      await tester.pumpWidget(
          MaterialApp(navigatorKey: App.navigatorKey, home: const Scaffold()));
      await tester.runAsync(() async {
        server.failure = 'offline';
        expect(await Webdav.uploadData(), isFalse);
        Webdav.reset();
        expect(Webdav.state.pending, isTrue);

        server.failure = '';
        server.requests.clear();
        Webdav.syncData();
        await until(() => !Webdav.state.pending);
        await Webdav.idle;
        expect(server.requests.where((r) => r.startsWith('PUT')), hasLength(1));
        Webdav.reset();
        expect(Webdav.state.pending, isFalse);

        server.requests.clear();
        Webdav.syncData();
        await until(() => server.requests.isNotEmpty);
        await Webdav.idle;
        // Time for an upload, which must not come.
        await Future.delayed(const Duration(seconds: 1));
        expect(server.requests, ['PROPFIND /']);
      });
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
