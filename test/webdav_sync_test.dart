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
        navigatorKey: App.navigatorKey,
        home: const OverlayWidget(Scaffold())));
    Future<void> settle(int seconds) async {
      for (int i = 0; i < seconds * 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Webdav.syncData();
    Webdav.syncData();
    await settle(4);
    final reported = tester.widgetList(find.text('同步失败，稍后可重试')).length;
    await settle(8);
    expect(appdata.settings[45] == config, isTrue, reason: 'config changed');
    expect(offline.attempts, 3);
    expect(reported, 1);
    expect(find.text('同步数据中'), findsNothing);
    expect(find.text('同步失败，稍后可重试'), findsNothing);

    // The next automatic sync tries again without bothering the user.
    Webdav.syncData();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('同步数据中'), findsNothing);
    await settle(4);
    expect(offline.attempts, 6);
    expect(find.text('同步失败，稍后可重试'), findsNothing);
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
}
