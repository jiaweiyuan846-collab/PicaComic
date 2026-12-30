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
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/accounts_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/io_tools.dart';

import '../fake_webdav.dart';

const retry = '数据刚恢复，请重试';

String _script(String origin, String batch) => '''
class OpenPage extends ComicSource {
  name = "Source $batch";
  key = "custom";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  account = {
    login: async (name, pwd) => {
      await Network.post("$origin/login/" + name, {}, "");
    },
    logout: () => this.deleteData("profile"),
  };
  comic = {
    loadEp: async () => ({images: ["$batch"]}),
    sendComment: async () => Network.post("$origin/comment", {}, ""),
  };
  favorites = {
    multiFolder: true,
    addFolder: async () => Network.post("$origin/add", {}, ""),
    deleteFolder: async () => Network.post("$origin/delete", {}, ""),
    loadFolders: async () => ({folders: {one: "One"}}),
    addOrDelFavorite: async () => Network.post("$origin/remove", {}, ""),
  };
}
''';

void main() {
  late Directory root;
  late SingleInstanceCookieJar jar;
  late HttpOverrides? previous;
  late HttpServer server;
  late String origin;
  final requests = <String>[];
  final owners = <String>[];
  const custom = 'custom';
  const builtins = ['picacg', 'ehentai', 'jm', 'hitomi', 'htmanga', 'nhentai'];

  setUpAll(() async {
    root = await initTestApp();
    previous = HttpOverrides.current;
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    await DownloadManager().init();
    jar = SingleInstanceCookieJar('${App.dataPath}/cookies.db');
    await JsEngine().init();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = 'http://127.0.0.1:${server.port}';
    NhentaiNetwork().baseUrl = origin;
    server.listen((request) async {
      await request.drain<void>();
      requests.add(request.uri.path);
      if (request.uri.path.startsWith('/login/')) {
        request.response.cookies.add(
            Cookie('owner', request.uri.pathSegments.last)..path = '/');
      } else if (request.uri.path == '/remove') {
        owners.add(request.cookies.singleWhere((c) => c.name == 'owner').value);
      }
      request.response.write('ok');
      await request.response.close();
    });
  });

  tearDownAll(() async {
    HttpOverrides.global = previous;
    await server.close(force: true);
    JsEngine().dispose();
    jar.dispose();
    SingleInstanceCookieJar.instance = null;
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // The SQLite handles can remain open on Windows.
    }
  });

  File file(String name) => File('${App.dataPath}/comic_source/$name');

  Map disk(String key) => jsonDecode(file('$key.data').readAsStringSync());

  Future<void> prepare(String key,
      {bool sameAccount = false, bool form = false}) async {
    requests.clear();
    owners.clear();
    resetSync();
    appdata.settings[45] = '';
    final dir = file('unused').parent;
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    appdata.settings[82] = builtins.map((s) => s == key ? '1' : '0').join();

    Future<void> seed(String batch, String owner, String version) async {
      jar.deleteAll();
      if (key == custom) {
        file('custom.js').writeAsStringSync(_script(origin, batch));
      }
      if (key == custom || key == 'nhentai') {
        jar.saveFromResponse(Uri.parse(origin), [
          Cookie(key == custom ? 'owner' : 'sessionid', owner)..path = '/',
        ]);
      }
      file('$key.data').writeAsStringSync(jsonEncode({
        if (!form || batch == 'new') 'account': [owner, 'dummy'],
        'profile': batch,
        'name': batch,
      }));
      appdata.settings[46] = version;
      await appdata.writeData(false);
    }

    await seed('new', 'A', '20');
    await exportDataToFile(false, '${root.path}/restore.picadata', version: 20);
    await seed('old', sameAccount ? 'A' : 'B', '10');
    await ComicSource.reload();
    if (key == 'nhentai') await NhentaiNetwork().init();
  }

  Future<void> restore(String mode) async {
    final epoch = SessionGate.epoch;
    final backup = File('${root.path}/restore.picadata');
    if (mode == 'manual') {
      await importBackup(backup.path, manual: true);
    } else {
      final dav = FakeWebdav();
      await dav.start();
      try {
        dav.files['/20.picadata'] = backup.readAsBytesSync();
        appdata.settings[45] = dav.config;
        expect(await Webdav.downloadData(), isTrue);
      } finally {
        await dav.stop();
      }
    }
    expect(SessionGate.epoch, epoch + 1);
  }

  Future<void> open(WidgetTester tester, {Widget home = const AccountsPage()}) =>
      tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: home,
      ));

  Future<void> Function() action(WidgetTester tester, String label) =>
      tester.widget<ListTile>(find.widgetWithText(ListTile, label)).onTap!
          as Future<void> Function();

  Future<void> settle(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  }

  for (final mode in ['manual', 'background']) {
    testWidgets('$mode: open accounts reloads before the next re-login',
        (tester) async {
      await tester.runAsync(() => prepare(custom));
      await open(tester);
      expect(find.text('Source old'), findsOneWidget);
      await tester.runAsync(() => restore(mode));
      await tester.pumpAndSettle();
      await tester.runAsync(action(tester, '重新登录'));
      final restored = ComicSource.find(custom)!;
      await tester.runAsync(() async {
        final result = await restored.favoriteData!.addOrDelFavorite!(
            'book', 'one', false);
        expect(result.success, isTrue);
      });
      expect(requests, ['/login/A', '/remove']);
      expect(owners, ['A']);
      expect(find.text('Source new'), findsOneWidget);
      expect(disk(custom)['account'].first, 'A');
      await settle(tester);
    });

    testWidgets('$mode: logout with deleteData signs out the restored instance',
        (tester) async {
      await tester.runAsync(() => prepare(custom, sameAccount: true));
      await open(tester);
      await tester.runAsync(() => restore(mode));
      await tester.pumpAndSettle();
      await tester.runAsync(action(tester, '退出登录'));
      await tester.pumpAndSettle();
      final current = ComicSource.find(custom)!;
      expect(current.isLogin, isFalse);
      expect(current.data.containsKey('profile'), isFalse);
      expect(disk(custom)['account'], isNull);
      expect(disk(custom).containsKey('profile'), isFalse);
      expect(find.text('登录'), findsOneWidget);
    });

    for (final key in [...builtins.where((k) => k != 'hitomi'), custom]) {
      testWidgets('$mode: $key stale logout cannot revoke the restored login',
          (tester) async {
        await tester.runAsync(() => prepare(key));
        await open(tester);
        final stale = action(tester, '退出登录');
        await tester.runAsync(() => restore(mode));
        await stale();
        await tester.pump();
        expect(disk(key)['account']?.first, 'A');
        expect(ComicSource.find(key)!.isLogin, isTrue);
        expect(find.text(retry), findsOneWidget);
        await settle(tester);
        await tester.tap(find.text('退出登录'));
        await settle(tester);
        expect(disk(key)['account'], isNull);
        expect(ComicSource.find(key)!.isLogin, isFalse);
        expect(find.text('登录'), findsOneWidget);
      });
    }

    testWidgets('$mode: credentials entered before restore cannot be submitted',
        (tester) async {
      await tester.runAsync(() => prepare(custom, form: true));
      await open(tester);
      await tester.tap(find.text('登录'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'B');
      await tester.enterText(find.byType(TextField).last, 'dummy');
      await tester.runAsync(() => restore(mode));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('继续'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      expect(requests, isEmpty);
      expect(find.text(retry), findsOneWidget);
      expect(find.text('Source new'), findsOneWidget);
      await settle(tester);
    });

    test('$mode: stale JS actions are inert but the open reader can continue',
        () async {
      await prepare(custom);
      final old = ComicSource.find(custom)!;
      final reader = CustomReadingData('book', 'Book', old, null);
      await restore(mode);
      final fav = old.favoriteData!;
      final results = [
        await old.login('B', 'dummy'),
        await old.account!.login!('B', 'dummy'),
        await fav.addOrDelFavorite!('id', 'one', false),
        await fav.addFolder!('two'),
        await fav.deleteFolder!('one'),
        await old.sendCommentFunc!('id', null, 'text', null),
      ];
      old.account!.logout();
      expect(requests, isEmpty);
      expect(results.map((r) => r.errorMessage), everyElement(retry));
      expect(disk(custom)['profile'], 'new');
      expect((await reader.loadEpNetwork(1)).data, ['new']);
      ComicSource.sources.clear();
      expect((await reader.loadEpNetwork(1)).error, isTrue);
    });
  }
}
