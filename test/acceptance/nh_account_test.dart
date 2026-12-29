import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/init.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/pages/accounts_page.dart';

import 'sync_harness.dart';

void main() {
  late SingleInstanceCookieJar jar;

  setUpAll(() async {
    await initTestApp();
    jar = SingleInstanceCookieJar('${App.dataPath}/sessions.db');
    ComicSource.sources = [nhentai];
  });
  setUp(() {
    jar.deleteAll();
    nhentai.data.clear();
    NhentaiNetwork().logged = false;
  });
  tearDownAll(() {
    ComicSource.sources = [];
    jar.dispose();
    SingleInstanceCookieJar.instance = null;
  });

  testWidgets('a stale NH marker cannot enable account actions', (tester) async {
    nhentai.data['account'] = 'ok';
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const AccountsPage()));
    expect(find.text('登录'), findsOneWidget);
    expect(find.text('退出登录'), findsNothing);
  });

  test('startup removes only the stale marker from stored NH data', () async {
    nhentai.data.addAll({'account': 'ok', 'option': 42});
    await nhentai.saveData();
    nhentai.data.clear();
    await checkOldData();
    await nhentai.loadData();
    expect(nhentai.data['account'], isNull);
    expect(nhentai.data['option'], 42);
  });

  test('startup keeps preferences when a live NH session has no marker',
      () async {
    nhentai.data['option'] = 17;
    await nhentai.saveData();
    nhentai.data.clear();
    final site = Uri.parse(NhentaiNetwork().baseUrl);
    jar.saveFromResponse(site, [Cookie('sessionid', site.host)]);
    await checkOldData();
    await nhentai.loadData();
    expect(nhentai.data['account'], isNotNull);
    expect(nhentai.data['option'], 17);
  });
}
