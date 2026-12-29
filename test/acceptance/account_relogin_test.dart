import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ht_manga.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/accounts_page.dart';

import 'sync_harness.dart';

void main() {
  late HttpOverrides? overrides;
  late SingleInstanceCookieJar jar;
  late HttpServer server;
  late Completer<void> started;
  late Completer<void> release;

  setUpAll(() async {
    await initTestApp();
    overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    jar = SingleInstanceCookieJar('${App.dataPath}/sessions.db');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    appdata.settings[31] = Uri(
        scheme: 'http', host: server.address.address, port: server.port).origin;
    server.listen((request) async {
      await request.drain<void>();
      started.complete();
      await release.future;
      request.response
        ..headers.contentType = ContentType.text
        ..add(utf8.encode(jsonEncode({'html': '登錄成功'})));
      await request.response.close();
    });
  });
  setUp(() {
    started = Completer<void>();
    release = Completer<void>();
  });
  tearDown(() {
    if (!release.isCompleted) release.complete();
    ComicSource.sources = [];
  });
  tearDownAll(() async {
    HttpOverrides.global = overrides;
    await server.close(force: true);
    jar.dispose();
    SingleInstanceCookieJar.instance = null;
  });

  Future<void> open(WidgetTester tester) => tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      builder: (_, child) => OverlayWidget(child!),
      home: const AccountsPage()));

  test('a late automatic login cannot replace a newer account', () async {
    late ComicSource source;
    source = ComicSource.named(
        key: 'example',
        name: 'Example',
        filePath: '',
        account: AccountConfig.named(
            login: (name, password) async {
              if (name == 'first') {
                started.complete();
                await release.future;
              }
              return source.saveLogin({'account': [name, password]});
            },
            logout: () {}));
    ComicSource.sources = [source];
    source.data = {'account': ['first', 'a']};
    final pending = source.reLogin();
    await started.future;
    source.data = {'account': ['next', 'b']};
    expect(await source.reLogin(), isTrue);
    release.complete();
    expect(await pending, isFalse);
    expect(source.data['account'].first == 'next', isTrue);
    source.data = {};
    await source.loadData();
    expect(source.data['account'].first == 'next', isTrue);
  });

  for (final variant in ['profile', 'session', 'HT']) {
    testWidgets('logout survives a late successful login ($variant)',
        (tester) async {
      var active = false;
      late ComicSource source;
      source = variant == 'HT' ? htManga : ComicSource.named(
          key: 'example',
          name: 'Example',
          filePath: '',
          account: AccountConfig.named(
              login: (name, password) async {
                if (variant == 'session') {
                  await source.saveLogin({'account': [name, password]});
                }
                started.complete();
                await release.future;
                if (variant == 'session') {
                  active = true;
                } else {
                  source.data['account'] = [name, password];
                  await source.saveData();
                }
                return const Res(true);
              },
              logout: () => active = false));
      ComicSource.sources = [source];
      source.data = {'account': ['a', 'b'], 'settings': 42};
      await source.saveData();
      await open(tester);
      final tile = tester.widget<ListTile>(find.widgetWithText(ListTile, '重新登录'));
      late Future<void> pending;
      await tester.runAsync(() async {
        pending = (tile.onTap! as Future<void> Function())();
        await started.future.timeout(const Duration(seconds: 10));
      });
      expect(started.isCompleted, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await open(tester);
      await tester.tap(find.text('退出登录'));
      await tester.pumpAndSettle();
      expect(source.isLogin, isFalse);
      await tester.runAsync(() async {
        release.complete();
        await pending.timeout(const Duration(seconds: 10));
      });
      expect(tester.takeException(), isNull);
      final inMemory = source.isLogin;
      source.data.clear();
      await tester.runAsync(source.loadData);
      expect([inMemory, source.isLogin], [false, false]);
      expect(source.data['settings'], 42);
      expect(active, isFalse);
    });
  }
}
