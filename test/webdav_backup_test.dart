import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webdav_client/webdav_client.dart' as dav;

import 'fake_webdav.dart';

void main() {
  late Directory root;
  late FakeWebdav server;
  late WebdavBackups backups;
  const now = 1700000000;
  const old = '/$now.picadata';
  const next = '/1700000001.picadata';
  final zip = emptyZip;

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
  });
  setUp(() async {
    server = FakeWebdav();
    await server.start();
    server.files[old] = zip;
    backups = WebdavBackups(dav.newClient(server.url), '/');
  });
  tearDown(() async {
    appdata.settings[45] = '';
    await server.stop();
  });
  tearDownAll(() => root.deleteSync(recursive: true));

  Future<String> export(int version) async {
    return (File('${root.path}/export')..writeAsBytesSync(zip)).path;
  }

  Future<bool> download([String? current]) => backups.download(current,
          (path) async {
        expect(File(path).readAsBytesSync(), zip);
        return true;
      }, '${root.path}/download');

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
          expect(await download(), isTrue);
          expect(server.requests.last, 'GET $old');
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

    test('verifies before pruning only backups of the same day', () async {
      const part = '/upload-${now - 86401}-1.part';
      const running = '/upload-${now - 60}-1.part';
      final kept = {
        '/${now - 100000}.picadata': zip,
        '/1700000005.jpg': [1],
        '/1700000006.picadata.part': [2],
        running: [3],
      };
      server.files.addAll({...kept, part: [4]});
      expect(await backups.publish(now, export), now + 1);
      expect([for (final w in server.writes) w.split('-').first], [
        'PUT /upload', 'MOVE /upload', 'DELETE $old', 'DELETE /upload', //
      ]);
      expect(server.files, {...kept, next: zip});
      expect(await download(), isTrue);
      expect(server.requests.last, 'GET $next');
    });

    test('cleanup failure keeps both complete versions', () async {
      server.failure = 'delete';
      expect(await backups.publish(now, export), now + 1);
      expect(server.files[old], zip);
      expect(server.files[next], zip);
    });
  });

  group('download', () {
    test('a truncated backup is skipped for the previous complete one',
        () async {
      server.files[next] = zip.sublist(0, zip.length - 1);
      server.files['/1700000002.picadata'] = [];
      expect(await download(), isTrue);
      expect(server.requests.last, 'GET $old');
      // Nothing complete is newer than the local data.
      expect(await download('$now'), isTrue);
      expect(server.requests.last, 'GET $next');
      // The next upload is newer than the broken ones.
      expect(await backups.publish(now, export), 1700000003);
    });

    test('a dropped connection is a failure, not an older backup', () async {
      server.files[next] = zip;
      server.failure = 'get';
      await expectLater(download(), throwsA(anything));
      expect(server.requests.last, 'GET $next');
    });

    test('the name without a version works, other files do not', () async {
      server.files
        ..clear()
        ..['/picadata'] = zip
        ..['/123.partial'] = [1];
      expect(await download(), isTrue);
      expect(server.requests.last, 'GET /picadata');
    });

    test('an empty directory only fails when the user asks for data', () async {
      server.files.clear();
      expect(await download('$now'), isTrue);
      expect(await download(), isFalse);
    });
  });

  group('sync', () {
    late List<String> imported;

    setUp(() {
      imported = [];
      Webdav.reset();
      Webdav.exporter = export;
      Webdav.importer = (path) async {
        // What the settings in the newest backup would do.
        imported.add(server.requests.last);
        appdata.settings[46] = '${now + 1}';
        return true;
      };
      appdata.settings[45] = server.config;
      appdata.settings[46] = '$now';
      appdata.implicitData[4] = '0';
    });

    test('works again after an outage with the same config', () async {
      server.failure = 'offline';
      expect(await Webdav.downloadData(), isFalse);
      server.failure = '';
      expect(await Webdav.downloadData(), isTrue);
      expect(appdata.settings[45] == server.config, isTrue);
      expect(imported, isEmpty);
    });

    test('merges a newer backup before replacing it', () async {
      server.files[next] = zip;
      server.failure = 'offline';
      expect(await Webdav.downloadData(), isFalse);
      expect(await Webdav.uploadData(), isFalse);
      server.failure = '';
      expect(await Webdav.uploadData(), isTrue);
      expect(imported, ['GET $next']);
      expect(server.requests.indexOf('GET $next'),
          lessThan(server.requests.indexWhere((r) => r.startsWith('PUT'))));
      expect(int.parse(appdata.settings[46]), greaterThan(now + 1));
      expect(server.files.keys, contains('/${appdata.settings[46]}.picadata'));

      // Merged once, later changes are uploaded directly.
      expect(await Webdav.uploadData(), isTrue);
      expect(imported, hasLength(1));
    });

    test('never replaces a backup that could not be merged', () async {
      server.files[next] = zip;
      Webdav.importer = (_) async => false;
      expect(await Webdav.uploadData(), isFalse);
      expect(server.writes, isEmpty);
      // Unless the user chooses to upload.
      expect(await Webdav.uploadData(server.config), isTrue);
      expect(await Webdav.uploadData(), isTrue);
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
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey, home: const Scaffold()));
      await tester.runAsync(() async {
        server.failure = 'offline';
        expect(await Webdav.uploadData(), isFalse);
        final prefs = await SharedPreferences.getInstance();
        await Future.delayed(const Duration(milliseconds: 50));
        expect(prefs.getStringList('implicitData')![4], '1');

        server.failure = '';
        server.requests.clear();
        Webdav.syncData();
        await Future.delayed(const Duration(seconds: 1));
        expect(server.requests.where((r) => r.startsWith('PUT')), hasLength(1));
        expect(prefs.getStringList('implicitData')![4], '0');

        server.requests.clear();
        Webdav.syncData();
        await Future.delayed(const Duration(seconds: 1));
        expect(server.requests, ['PROPFIND /']);
      });
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
