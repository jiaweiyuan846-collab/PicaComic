import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_webdav.dart';

/// Every sync attempt creates one client. All requests are answered with 400.
class _Offline extends HttpOverrides {
  final HttpOverrides mock;
  int attempts = 0;
  _Offline(this.mock);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    attempts++;
    return mock.createHttpClient(context);
  }
}

void main() {
  late Directory root;
  late HttpOverrides mock;
  const config = 'http://127.0.0.1:1;user;secret;/';

  setUpAll(() async {
    root = await initTestApp();
    mock = HttpOverrides.current!;
  });
  tearDown(() {
    appdata.settings[45] = '';
    HttpOverrides.global = mock;
  });
  tearDownAll(() => root.deleteSync(recursive: true));

  testWidgets('an outage keeps sync enabled and is reported once',
      (tester) async {
    final offline = HttpOverrides.global = _Offline(mock);
    appdata.settings[45] = config;
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const OverlayWidget(Scaffold())));
    Future<void> settle(int seconds) async {
      for (int i = 0; i < seconds * 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Webdav.syncData();
    Webdav.syncData();
    await settle(4);
    final reported =
        tester.widgetList(find.textContaining('同步失败，稍后可重试')).length;
    await settle(8);
    expect(appdata.settings[45] == config, isTrue, reason: 'config changed');
    expect(offline.attempts, 3);
    expect(reported, 1);
    expect(find.text('同步数据中'), findsNothing);
    expect(find.textContaining('同步失败，稍后可重试'), findsNothing);

    // The next automatic sync tries again without bothering the user.
    Webdav.syncData();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('同步数据中'), findsNothing);
    await settle(4);
    expect(offline.attempts, 6);
    expect(find.textContaining('同步失败，稍后可重试'), findsNothing);
    expect(appdata.settings[45] == config, isTrue);
    await settle(60);
    expect(offline.attempts, 6);
  });

  test('a config that an older version disabled is restored', () async {
    final prefs = await SharedPreferences.getInstance();
    final file = File('${root.path}/settings');
    for (final (saved, expected) in [
      ('$config;0', config),
      (config, config),
      ('', ''),
    ]) {
      file.writeAsStringSync(
          jsonEncode(List.of(appdata.settings)..[45] = saved));
      await appdata.readSettings(prefs);
      expect(appdata.settings[45] == expected, isTrue);
    }
  });

  test('a failed upload keeps the cloud backup and the local version',
      () async {
    HttpOverrides.global = null;
    final server = FakeWebdav();
    await server.start();
    addTearDown(server.stop);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    server.files['/$now.picadata'] = emptyZip;
    appdata.settings[46] = '123';
    for (final failure in ['put', 'offline']) {
      server.failure = failure;
      expect(await Webdav.uploadData(server.config), isFalse);
      expect(server.files['/$now.picadata'], emptyZip);
      expect(appdata.settings[46], '123');
    }
  });

  group('backups of other devices', () {
    late FakeWebdav server;
    late List<String> imported;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    setUp(() async {
      HttpOverrides.global = null;
      server = FakeWebdav();
      await server.start();
      resetSync();
      imported = [];
      appdata.settings[45] = server.config;
      appdata.settings[46] = '0';
      Webdav.exporter = (_) async =>
          (File('${root.path}/export')..writeAsBytesSync(emptyZip)).path;
      Webdav.importer = (_) async {
        imported.add(server.requests.last);
        return true;
      };
    });
    tearDown(() => server.stop());

    test('are kept when they arrive after the last sync', () async {
      server.files['/${now - 60}.picadata'] = emptyZip;
      expect(await Webdav.downloadData(), isTrue);
      server.files['/${now - 30}.picadata'] = emptyZip;
      expect(await Webdav.uploadData(), isTrue);
      expect(imported, contains('GET /${now - 30}.picadata'));
      expect(server.files.keys,
          containsAll(['/${now - 60}.picadata', '/${now - 30}.picadata']));
    });

    test('are kept when they replace one that was merged', () async {
      final name = '/${now - 60}.picadata';
      server.files[name] = emptyZip;
      expect(await Webdav.downloadData(), isTrue);
      final other = [...emptyZip.take(20), 1, 0, 65];
      server.files[name] = other;
      expect(await Webdav.uploadData(), isTrue);
      expect(imported, hasLength(2));
      expect(server.files[name], other);
    });

    test('are not covered by a version that an older app saved', () async {
      server.files['/${now - 60}.picadata'] = emptyZip;
      appdata.settings[46] = '${now + 1000}';
      expect(await Webdav.uploadData(), isTrue);
      expect(imported, ['GET /${now - 60}.picadata']);
      expect(server.files, contains('/${now - 60}.picadata'));
    });

    test('are kept when the user uploads without merging', () async {
      server.files['/${now - 60}.picadata'] = emptyZip;
      expect(await Webdav.uploadData(server.config), isTrue);
      expect(imported, isEmpty);
      expect(server.files, hasLength(2));
    });

    test('are not deleted when they are folders or unfinished', () async {
      final folder = '/upload-${now - 90000}-1.part';
      final part = '/upload-${now - 90000}-2.part';
      server.directories.addAll([folder, '/${now - 60}.picadata']);
      server.files[part] = [1];
      expect(await Webdav.uploadData(server.config), isTrue);
      expect(server.directories, hasLength(2));
      expect(server.files, contains(part));
      expect(server.writes.where((r) => r.startsWith('DELETE')), isEmpty);
    });

    test('an own backup that an older app deleted is uploaded again', () async {
      expect(await Webdav.uploadData(), isTrue);
      server.files
        ..clear()
        ..['/${now + 60}.picadata'] = emptyZip;
      expect(await Webdav.downloadData(), isTrue);
      expect(Webdav.state.pending, isTrue);
      expect(await Webdav.uploadData(), isTrue);
      expect(server.files, hasLength(2));
    });
  });
}
