import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/pages/ehentai/eh_login_page.dart';
import 'package:sqlite3/sqlite3.dart';

import 'delayed_client.dart';
import 'sync_harness.dart';

void main() {
  late SingleInstanceCookieJar jar;
  final sites = [Uri.https('e-hentai.org'), Uri.https('exhentai.org')];

  setUpAll(() async {
    await initTestApp();
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    jar = SingleInstanceCookieJar('${App.dataPath}/sessions.db');
  });
  setUp(() {
    EhNetwork.cache = null;
    ehentai.data.clear();
    jar.deleteAll();
    for (final site in sites) {
      jar.saveFromResponse(site, [Cookie('marker', site.host)]);
    }
  });
  tearDownAll(() {
    EhNetwork.cache = null;
    jar.dispose();
    SingleInstanceCookieJar.instance = null;
  });

  bool hasMarker(Uri site) =>
      jar.loadForRequest(site).any((item) => item.name == 'marker');

  Future<DelayedClient> start(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold()));
    App.globalTo(() => const EhLoginPage());
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'a');
    await tester.enterText(find.byType(TextField).at(1), 'b');
    final login = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '登录'));
    final client = DelayedClient();
    HttpOverrides.runZoned(login.onPressed!, createHttpClient: (_) => client);
    for (int i = 0; i < 10 && !client.started; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(client.started, isTrue);
    return client;
  }

  testWidgets('failed validation leaves both existing sessions untouched',
      (tester) async {
    final client = await start(tester);
    final kept = sites.every(hasMarker);
    client.respond(403);
    await tester.pumpAndSettle();
    expect(find.text('登录失败'), findsOneWidget);
    expect(kept, isTrue);
    expect(sites.every(hasMarker), isTrue);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('leaving before validation cannot replace an existing session',
      (tester) async {
    final client = await start(tester);
    App.globalBack();
    await tester.pumpAndSettle();
    client.respond(200);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(sites.every(hasMarker), isTrue);
    expect(ehentai.data.containsKey('name'), isFalse);
  });

  testWidgets('a verified login replaces both sessions together',
      (tester) async {
    final client = await start(tester);
    final kept = sites.every(hasMarker);
    client.respond(200);
    await tester.pumpAndSettle();
    expect(find.text('登录成功'), findsOneWidget);
    expect(kept, isTrue);
    for (final site in sites) {
      expect(hasMarker(site), isFalse);
      expect(jar.loadForRequest(site).length, greaterThanOrEqualTo(2));
    }
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('profile write failure keeps both previous sessions and profile',
      (tester) async {
    ehentai.data = {'name': 'previous', 'option': 42};
    await ehentai.saveData();
    final blocked = Directory('${App.dataPath}/comic_source/ehentai.data.tmp')
      ..createSync();
    addTearDown(() => blocked.deleteSync());
    final client = await start(tester);
    client.respond(200);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(sites.every(hasMarker), isTrue);
    expect(find.text('登录成功'), findsNothing);
    expect(find.text('登录失败'), findsOneWidget);
    expect(find.byType(EhLoginPage), findsOneWidget);
    expect(ehentai.data['name'] == 'previous', isTrue);
    await tester.runAsync(ehentai.loadData);
    expect(ehentai.data['name'] == 'previous', isTrue);
    expect(ehentai.data['option'], 42);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a verified login is persisted before its success message',
      (tester) async {
    ehentai.data['option'] = 42;
    final client = await start(tester);
    client.respond(200);
    await tester.pumpAndSettle();
    expect(find.text('登录成功'), findsOneWidget);
    ehentai.data = {};
    await tester.runAsync(ehentai.loadData);
    expect(ehentai.isLogin, isTrue);
    expect(ehentai.data['option'], 42);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a busy commit restores the profile as well as both sessions',
      (tester) async {
    ehentai.data = {'name': 'previous', 'option': 42};
    await ehentai.saveData();
    final client = await start(tester);
    final reader = sqlite3.open(jar.path);
    try {
      reader.execute('BEGIN');
      reader.select('SELECT 1 FROM cookies LIMIT 1');
      client.respond(200);
      await tester.pumpAndSettle();
    } finally {
      reader.dispose();
    }
    expect(tester.takeException(), isNull);
    expect(sites.every(hasMarker), isTrue);
    expect(find.text('登录失败'), findsOneWidget);
    expect(ehentai.isLogin, isFalse);
    ehentai.data = {};
    await tester.runAsync(ehentai.loadData);
    expect(ehentai.isLogin, isFalse);
    expect(ehentai.data['name'] == 'previous', isTrue);
    expect(ehentai.data['option'], 42);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a locked database cannot start an unawaited live write',
      (tester) async {
    final client = await start(tester);
    final db = sqlite3.open(jar.path);
    db.execute("CREATE TRIGGER blocked BEFORE INSERT ON cookies "
        "BEGIN SELECT RAISE(ABORT,'busy'); END");
    addTearDown(() {
      db.execute('DROP TRIGGER blocked');
      db.dispose();
    });
    client.respond(200);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('登录失败'), findsOneWidget);
    expect(sites.every(hasMarker), isTrue);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a rejected replacement keeps the two previous sessions',
      (tester) async {
    final client = await start(tester);
    final db = sqlite3.open(jar.path);
    db.execute("CREATE TRIGGER denied BEFORE INSERT ON cookies "
        "WHEN NEW.domain LIKE '%exhentai.org' "
        "BEGIN SELECT RAISE(ABORT,'busy'); END");
    addTearDown(() {
      db.execute('DROP TRIGGER denied');
      db.dispose();
    });
    client.respond(200);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('登录失败'), findsOneWidget);
    expect(sites.every(hasMarker), isTrue);
    expect(ehentai.data.containsKey('name'), isFalse);
    await tester.pump(const Duration(seconds: 3));
  });
}
