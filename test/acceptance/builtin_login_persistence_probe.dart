// Standalone check for a tree with the account UI and the built-in providers.
// Run with flutter test --no-pub test/acceptance/builtin_login_persistence_probe.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/built_in/hitomi.dart';
import 'package:pica_comic/comic_source/built_in/ht_manga.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/accounts_page.dart';

import 'delayed_client.dart';
import 'sync_harness.dart';

class _OfflinePica extends Fake implements PicacgNetwork {
  @override
  Profile? user;

  @override
  Future<Res<String>> login(String email, String password) async =>
      const Res('sample');

  @override
  Future<Res<Profile>> getProfile([bool log = true, String? candidate]) async =>
      Res(Profile('user', '', '', 0, 1, 'demo', '', false, '', ''));
}

class _OfflineJm extends JmNetwork {
  _OfflineJm() : super.create();

  @override
  String get baseUrl => Uri.https('example.invalid').origin;

  @override
  Future<Res<dynamic>> post(String url, String data) async =>
      const Res({'username': 'demo', 'uid': 2});

  @override
  Future<void> updateImgUrl(int index) async {}
}

void main() {
  late SingleInstanceCookieJar jar;
  final originalJm = jmNetwork;
  final nh = NhentaiNetwork();
  setUpAll(() async {
    await initTestApp();
    appdata.settings[8] = '';
    appdata.settings[15] = '0';
    appdata.settings[31] = Uri.https('example.invalid').origin;
    appdata.settings[37] = '0';
    appdata.settings[58] = '0';
    appdata.settings[88] = '0';
    jar = SingleInstanceCookieJar('${App.dataPath}/sessions.db');
    await nh.init();
    jmNetwork = _OfflineJm();
  });
  setUp(() {
    jar.deleteAll();
    PicacgNetwork.cache = _OfflinePica();
    EhNetwork.cache = null;
    nh.logged = false;
  });
  tearDownAll(() {
    ComicSource.sources = [];
    PicacgNetwork.cache = null;
    EhNetwork.cache = null;
    jmNetwork = originalJm;
    jar.dispose();
    SingleInstanceCookieJar.instance = null;
  });

  Future<void> open(WidgetTester tester, ComicSource source) async {
    ComicSource.sources = [source];
    source.data = {'option': 42};
    await source.saveData();
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const AccountsPage()));
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
  }

  Future<void> reload(WidgetTester tester, ComicSource source,
      {bool logged = true}) async {
    expect(tester.takeException(), isNull);
    expect(source.isLogin, logged);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpWidget(const SizedBox.shrink());
    source.data = {};
    PicacgNetwork.cache = null;
    EhNetwork.cache = null;
    nh.logged = false;
    await tester.runAsync(source.loadData);
    expect(source.data['option'], 42);
    expect(source.isLogin, logged, reason: 'login state after cold reload');
    if (!logged) return;
    if (source.account!.login != null) {
      expect(source.data['account'] is List &&
          source.data['account'].first == 'demo', isTrue);
    }
    if (source == picacg) {
      expect(source.data['user'] is Map, isTrue);
      expect(network.user?.name == 'demo', isTrue);
    }
    if (source == nhentai) {
      await nh.init();
      expect(nh.logged, isTrue);
    }
  }

  for (final source in [picacg, jm, htManga, ehentai]) {
    testWidgets('${source.key} sign-in persists after clearing memory',
        (tester) async {
      await open(tester, source);
      await tester.enterText(find.byType(TextField).at(0), 'demo');
      await tester.enterText(find.byType(TextField).at(1), 'test');
      if (source == htManga || source == ehentai) {
        final submit = source == htManga
            ? tester.widget<Button>(find.widgetWithText(Button, '继续')).onPressed
            : tester.widget<FilledButton>(
                find.widgetWithText(FilledButton, '登录')).onPressed!;
        final client = DelayedClient();
        HttpOverrides.runZoned(submit, createHttpClient: (_) => client);
        for (int i = 0; i < 10 && !client.started; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(client.started, isTrue);
        client.respond(200, body: jsonEncode({'html': '登錄成功'}));
      } else {
        await tester.tap(find.text('继续'));
      }
      await tester.pumpAndSettle();
      expect(find.text('登录成功'), findsOneWidget);
      await reload(tester, source);
    });
  }

  testWidgets('Pica refuses success when its profile cannot be persisted',
      (tester) async {
    await open(tester, picacg);
    final blocked = Directory('${App.dataPath}/comic_source/${picacg.key}.data.tmp')
      ..createSync();
    addTearDown(() => blocked.deleteSync());
    await tester.enterText(find.byType(TextField).first, 'demo');
    await tester.enterText(find.byType(TextField).last, 'test');
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(find.text('登录成功'), findsNothing);
    expect(find.text('继续'), findsOneWidget);
    expect(network.user, isNull);
    await reload(tester, picacg, logged: false);
  });

  testWidgets('NH desktop sign-in persists after clearing memory',
      (tester) async {
    const window = MethodChannel('webview_window');
    const messages = MethodChannel('webview_message/client_channel');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(messages, (_) async => null);
    messenger.setMockMethodCallHandler(window, (call) async {
      switch (call.method) {
        case 'isWebviewAvailable':
          return true;
        case 'create':
          return 1;
        case 'getAllCookies':
          return [
            {
              'name': 'sessionid',
              'value': 'sample',
              'domain': Uri.parse(nh.baseUrl).host,
              'path': '/',
            }
          ];
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(window, null);
      messenger.setMockMethodCallHandler(messages, null);
    });
    await open(tester, nhentai);
    await tester.pump(const Duration(milliseconds: 250));
    for (final event in ['onWebMessageReceived', 'onWindowClose']) {
      final data = const StandardMethodCodec().encodeMethodCall(MethodCall(event, {
        'id': 1,
        if (event == 'onWebMessageReceived')
          'message': jsonEncode({
            'id': 'document_created',
            'data': {'title': 'nhentai test', 'ua': 'test'}
          }),
      }));
      await messenger.handlePlatformMessage(window.name, data, null);
      await tester.pump();
    }
    await tester.pumpAndSettle();
    await reload(tester, nhentai);
  });

  test('Hitomi has no account entry point', () => expect(hitomi.account, isNull));
}
