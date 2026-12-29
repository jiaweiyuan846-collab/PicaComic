@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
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
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/accounts_page.dart';
import 'package:pica_comic/tools/io_tools.dart';

import '../fake_webdav.dart';

void main() {
  late Directory root;
  late SingleInstanceCookieJar jar;
  HttpOverrides? prevHttp;

  String makeSourceScript(String origin, {String key = 'cust_auth'}) => '''
class CustAuthSource extends ComicSource {
  name = "CustAuth";
  key = "$key";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  url = "https://example.invalid/$key.js";
  account = {
    login: async (account, pwd) => {
      let res = await Network.post("$origin/login", {
        "Content-Type": "application/json"
      }, JSON.stringify({ account, pwd }));
      if (res.status !== 200) throw "login rejected";
      let body = JSON.parse(res.body);
      await this.saveData("token", body.token);
      return "ok";
    },
    logout: () => {
      this.deleteData("token");
    },
  };
  comic = {
    loadEp: async (comicId, epId) => {
      let res = await Network.get("$origin/ep");
      let body = JSON.parse(res.body);
      if (body.refreshToken) {
        await this.saveData("token", body.refreshToken);
      }
      return { images: body.images };
    },
  };
  favorites = {
    multiFolder: false,
    addOrDelFavorite: async (comicId, folderId, isAdding) => {
      let token = this.loadData("token") || "";
      let res = await Network.post("$origin/fav_del", {
        "Content-Type": "application/json",
        "X-Token": token
      }, JSON.stringify({ comicId, isAdding }));
      if (res.status !== 200) throw "fav failed";
      return "ok";
    },
    loadComics: async (page, folder) => {
      let token = this.loadData("token") || "";
      let res = await Network.get("$origin/favs", { "X-Token": token });
      if (res.status === 401) throw "Login expired";
      return { comics: [], maxPage: 1 };
    },
  };
}
''';

  Future<void> resetEnv() async {
    final dir = Directory('${App.dataPath}/comic_source');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    appdata.settings[82] = '000000';
    appdata.settings[46] = '1';
    ComicSource.sources = [];
    jar.deleteAll();
    if (!JsEngine.isOpen) {
      await JsEngine().init();
    } else {
      JsEngine().runCode('ComicSource.sources = {};');
    }
  }

  setUpAll(() async {
    root = await initTestApp();
    prevHttp = HttpOverrides.current;
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    jar = SingleInstanceCookieJar('${App.dataPath}/cookies.db');
    await JsEngine().init();
  });

  setUp(() async {
    await resetEnv();
  });

  tearDownAll(() {
    HttpOverrides.global = prevHttp;
    if (JsEngine.isOpen) {
      try {
        JsEngine().dispose();
      } catch (_) {}
    }
    jar.dispose();
    SingleInstanceCookieJar.instance = null;
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows SQLite handle.
    }
  });

  test('Repro 1: B auto-relogin during background sync to A cannot overwrite A session or disk',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    final loginStarted = Completer<void>();
    final loginRelease = Completer<void>();
    final delCalls = <(String?, String?)>[];
    var favCalls = 0;

    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      if (req.uri.path == '/favs') {
        favCalls++;
        if (favCalls == 1) {
          req.response.statusCode = 401;
        } else {
          req.response.write('{"comics":[]}');
        }
      } else if (req.uri.path == '/login') {
        final data = jsonDecode(body) as Map<String, dynamic>;
        final user = data['account'] as String;
        if (!loginStarted.isCompleted) loginStarted.complete();
        await loginRelease.future;
        req.response
          ..cookies.add(Cookie('sid', 'sess_${user}_new'))
          ..write(jsonEncode({'token': 'tok_${user}_new'}));
      } else if (req.uri.path == '/fav_del') {
        delCalls.add((
          req.headers.value('x-token'),
          req.headers.value(HttpHeaders.cookieHeader),
        ));
        req.response.write('{"ok":true}');
      }
      await req.response.close();
    });

    // Build backup A (version 5).
    File('${App.dataPath}/comic_source/cust_auth.js')
        .writeAsStringSync(makeSourceScript(origin));
    File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
        jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
    jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'sess_A')]);
    final backupA = '${root.path}/backup_a.picadata';
    await exportDataToFile(false, backupA, version: 5);

    // Switch local state to B (version 1).
    File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
        jsonEncode({'account': ['B', 'passB'], 'token': 'tok_B_old'}));
    jar.deleteAll();
    jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'sess_B_old')]);
    appdata.settings[46] = '1';
    await ComicSource.reload();

    // B opens favorites -> 401 -> triggers auto-relogin -> hangs on /login.
    final favFuture =
        ComicSource.find('cust_auth')!.favoriteData!.loadComic(1);
    await loginStarted.future;

    // Background sync starts restoring backup A.
    final restoreFuture = importBackup(backupA);
    await Future<void>.delayed(const Duration(milliseconds: 80));

    // Release B's login response.
    loginRelease.complete();
    await restoreFuture;
    await favFuture;

    // Memory & cold reload from disk MUST be A, never B.
    final current = ComicSource.find('cust_auth')!;
    expect(current.data['account'], ['A', 'passA']);
    expect(current.data['token'], 'tok_A');
    current.data = {};
    await current.loadData();
    expect(current.data['account'], ['A', 'passA']);
    expect(current.data['token'], 'tok_A');

    // Next unfavorite MUST send A's token and A's cookie, never B's.
    final delRes = await current.favoriteData!.addOrDelFavorite!('99', '', false);
    expect(delRes.error, isFalse, reason: delRes.errorMessage);
    expect(delCalls, hasLength(1));
    expect(delCalls.single.$1, 'tok_A');
    expect(delCalls.single.$2, contains('sid=sess_A'));
    expect(delCalls.single.$2, isNot(contains('B')));
  });

  test('Repro 2: manual restore of logged-out backup while B login is pending ends logged out',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    final loginStarted = Completer<void>();
    final loginRelease = Completer<void>();

    server.listen((req) async {
      await req.drain<void>();
      if (!loginStarted.isCompleted) loginStarted.complete();
      await loginRelease.future;
      req.response
        ..cookies.add(Cookie('sid', 'sess_B_late'))
        ..write(jsonEncode({'token': 'tok_B_late'}));
      await req.response.close();
    });

    // Build logged-out backup.
    File('${App.dataPath}/comic_source/cust_auth.js')
        .writeAsStringSync(makeSourceScript(origin));
    File('${App.dataPath}/comic_source/cust_auth.data')
        .writeAsStringSync(jsonEncode({'account': null}));
    final loggedOutBackup = '${root.path}/logged_out.picadata';
    await exportDataToFile(false, loggedOutBackup);

    // Log in B locally and start a pending login/relogin.
    File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
        jsonEncode({'account': ['B', 'passB'], 'token': 'tok_B'}));
    jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'sess_B')]);
    await ComicSource.reload();

    final loginFuture = ComicSource.find('cust_auth')!.reLogin();
    await loginStarted.future;

    // Start manual restore of logged-out backup, then release B's login.
    final restoreFuture = importBackup(loggedOutBackup, manual: true);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    loginRelease.complete();

    await restoreFuture;
    await loginFuture;

    final current = ComicSource.find('cust_auth')!;
    expect(current.isLogin, isFalse);
    expect(current.data['token'], isNull);
    expect(jar.loadForRequest(Uri.parse(origin)), isEmpty);

    // Cold reload from disk must also remain logged out.
    current.data = {};
    await current.loadData();
    expect(current.isLogin, isFalse);
    expect(current.data['token'], isNull);
  });

  test('Stale non-login loadEp response after restore delivers images without writing stale cookie or data',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    final epStarted = Completer<void>();
    final epRelease = Completer<void>();

    server.listen((req) async {
      await req.drain<void>();
      if (req.uri.path == '/ep') {
        if (!epStarted.isCompleted) epStarted.complete();
        await epRelease.future;
        req.response
          ..cookies.add(Cookie('sid', 'stale_B_cookie'))
          ..write(jsonEncode({
            'images': ['$origin/1.png'],
            'refreshToken': 'stale_B_token',
          }));
      }
      await req.response.close();
    });

    // Export backup A.
    File('${App.dataPath}/comic_source/cust_auth.js')
        .writeAsStringSync(makeSourceScript(origin));
    File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
        jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
    jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'sess_A')]);
    final backupA = '${root.path}/ep_backup_a.picadata';
    await exportDataToFile(false, backupA);

    // Start on B and kick off loadEp (which hangs on /ep).
    File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
        jsonEncode({'account': ['B', 'passB'], 'token': 'tok_B'}));
    jar.deleteAll();
    jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'sess_B')]);
    await ComicSource.reload();

    final epFuture = ComicSource.find('cust_auth')!.loadComicPages!('1', '1');
    await epStarted.future;

    // Restore backup A completes while /ep is still in-flight (loadEp is NOT a login).
    await importBackup(backupA, manual: true);

    // Now release the stale /ep response carrying stale_B_cookie & refreshToken.
    epRelease.complete();
    final epRes = await epFuture.timeout(const Duration(seconds: 10));

    // Reader/download still receives the images cleanly!
    expect(epRes.error, isFalse, reason: epRes.errorMessage);
    expect(epRes.data, ['$origin/1.png']);

    // Stale cookie MUST NOT overwrite A's session in cookies.db.
    final cookies = jar.loadForRequest(Uri.parse(origin));
    expect(cookies.map((c) => '${c.name}=${c.value}'), ['sid=sess_A']);

    // Stale saveData MUST NOT overwrite A's token in memory or on disk.
    final current = ComicSource.find('cust_auth')!;
    expect(current.data['token'], 'tok_A');
    current.data = {};
    await current.loadData();
    expect(current.data['token'], 'tok_A');
  });

  test('Restore times out when custom login hangs, leaving disk untouched and retrying cleanly later',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    final loginStarted = Completer<void>();
    final loginRelease = Completer<void>();
    server.listen((req) async {
      await req.drain<void>();
      if (!loginStarted.isCompleted) loginStarted.complete();
      await loginRelease.future;
      req.response.write(jsonEncode({'token': 'tok_B_done'}));
      await req.response.close();
    });

    // Export backup A and upload to FakeWebdav.
    File('${App.dataPath}/comic_source/cust_auth.js')
        .writeAsStringSync(makeSourceScript(origin));
    File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
        jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
    jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'sess_A')]);
    final backupA = '${root.path}/timeout_a.picadata';
    await exportDataToFile(false, backupA, version: 5);

    resetSync();
    final dav = FakeWebdav();
    await dav.start();
    addTearDown(dav.stop);
    dav.files['/5.picadata'] = File(backupA).readAsBytesSync();

    // Switch local state to B.
    final dataFile = File('${App.dataPath}/comic_source/cust_auth.data');
    dataFile.writeAsStringSync(
        jsonEncode({'account': ['B', 'passB'], 'token': 'tok_B'}));
    final beforeBytes = dataFile.readAsBytesSync();
    jar.deleteAll();
    jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'sess_B')]);
    appdata.settings[46] = '1';
    await ComicSource.reload();

    final prevTimeout = CustomLoginGate.restoreWaitTimeout;
    CustomLoginGate.restoreWaitTimeout = const Duration(milliseconds: 120);
    addTearDown(() => CustomLoginGate.restoreWaitTimeout = prevTimeout);

    // Hang B's login.
    final loginFuture = ComicSource.find('cust_auth')!.reLogin();
    await loginStarted.future;

    // 1. Manual importData aborts without touching disk and sets user-facing message.
    final manualOk = await importData(backupA, true);
    expect(manualOk, isFalse);
    expect(importMessage, contains('CustAuth'));
    expect(importMessage, contains('正在登录，请稍后再试'));
    expect(dataFile.readAsBytesSync(), beforeBytes);
    expect(jar.loadForRequest(Uri.parse(origin)).single.value, 'sess_B');

    // 2. Background WebDAV restore fails normally without touching disk.
    final davOk = await Webdav.downloadData(dav.config);
    expect(davOk, isFalse);
    expect(dataFile.readAsBytesSync(), beforeBytes);

    // 3. Once B's login finishes, the next WebDAV sync succeeds cleanly with A.
    loginRelease.complete();
    await loginFuture;
    final retryOk = await Webdav.downloadData(dav.config);
    expect(retryOk, isTrue);
    expect(ComicSource.find('cust_auth')!.data['account'], ['A', 'passA']);
    expect(ComicSource.find('cust_auth')!.data['token'], 'tok_A');
    expect(jar.loadForRequest(Uri.parse(origin)).single.value, 'sess_A');
  });

  test('New reLogin arriving during restore waits and runs with restored account',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    final loginAccounts = <String>[];
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final data = jsonDecode(body) as Map<String, dynamic>;
      final user = data['account'] as String;
      loginAccounts.add(user);
      req.response
        ..cookies.add(Cookie('sid', 'sess_${user}_re'))
        ..write(jsonEncode({'token': 'tok_${user}_re'}));
      await req.response.close();
    });

    // Export backup A and logged-out backup.
    File('${App.dataPath}/comic_source/cust_auth.js')
        .writeAsStringSync(makeSourceScript(origin));
    File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
        jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
    final backupA = '${root.path}/queue_a.picadata';
    await exportDataToFile(false, backupA);

    File('${App.dataPath}/comic_source/cust_auth.data')
        .writeAsStringSync(jsonEncode({'account': null}));
    final backupOut = '${root.path}/queue_out.picadata';
    await exportDataToFile(false, backupOut);

    // Start locally as B.
    File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
        jsonEncode({'account': ['B', 'passB'], 'token': 'tok_B'}));
    await ComicSource.reload();

    // Hold the restore gate, fire reLogin on B, then run restore to A.
    final gate = await CustomLoginGate.beginRestore();
    final oldSource = ComicSource.find('cust_auth')!;
    final queuedRelogin = oldSource.reLogin();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(loginAccounts, isEmpty);
    // Simulate restore completing to A before releasing gate.
    File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
        jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
    await ComicSource.reload();
    gate();

    expect(await queuedRelogin.timeout(const Duration(seconds: 5)), isTrue);
    expect(loginAccounts, ['A']);
    expect(ComicSource.find('cust_auth')!.data['token'], 'tok_A_re');

    // Same when restore switches to logged-out backup -> queued reLogin returns false.
    loginAccounts.clear();
    final gate2 = await CustomLoginGate.beginRestore();
    final queuedLoggedOut = ComicSource.find('cust_auth')!.reLogin();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    File('${App.dataPath}/comic_source/cust_auth.data')
        .writeAsStringSync(jsonEncode({'account': null}));
    await ComicSource.reload();
    gate2();

    expect(await queuedLoggedOut.timeout(const Duration(seconds: 5)), isFalse);
    expect(loginAccounts, isEmpty);
    expect(ComicSource.find('cust_auth')!.isLogin, isFalse);
  });

  group('Deadlock safety', () {
    test('re-entrant login inside login completes without deadlock', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      var calls = 0;
      server.listen((req) async {
        await req.drain<void>();
        calls++;
        req.response.write(jsonEncode({'token': 'tok_$calls'}));
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/cust_auth.js')
          .writeAsStringSync(makeSourceScript(origin));
      await ComicSource.reload();
      final source = ComicSource.find('cust_auth')!;

      // Nested login invoked inside CustomLoginGate.runLogin must not deadlock.
      final res = await CustomLoginGate.runLogin('cust_auth', (_) {
        return source.login('A', 'passA');
      }).timeout(const Duration(seconds: 5));
      expect(res.error, isFalse, reason: res.errorMessage);
      expect(calls, 1);
      expect(source.isLogin, isTrue);
    });

    test('reLogin triggered during restore completes without deadlock', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final users = <String>[];
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        users.add((jsonDecode(body) as Map)['account'] as String);
        req.response.write(jsonEncode({'token': 'tok_after'}));
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/cust_auth.js')
          .writeAsStringSync(makeSourceScript(origin));
      File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
          jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
      final backupA = '${root.path}/reenter_restore.picadata';
      await exportDataToFile(false, backupA);

      File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
          jsonEncode({'account': ['B', 'passB'], 'token': 'tok_B'}));
      await ComicSource.reload();

      Future<bool>? midRestoreRelogin;
      final restoreFuture = importBackup(backupA, manual: true);
      // Trigger reLogin concurrently while restore is executing.
      midRestoreRelogin = ComicSource.find('cust_auth')!.reLogin();

      await restoreFuture.timeout(const Duration(seconds: 10));
      final reloginResult =
          await midRestoreRelogin.timeout(const Duration(seconds: 10));
      expect(reloginResult, isTrue);
      expect(ComicSource.find('cust_auth')!.data['account'], ['A', 'passA']);
      expect(users, isNotEmpty);
    });

    test('throwing custom login releases gate so waiting restore succeeds',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final started = Completer<void>();
      final release = Completer<void>();
      server.listen((req) async {
        await req.drain<void>();
        if (!started.isCompleted) started.complete();
        await release.future;
        req.response.statusCode = 500;
        req.response.write('boom');
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/cust_auth.js')
          .writeAsStringSync(makeSourceScript(origin));
      File('${App.dataPath}/comic_source/cust_auth.data').writeAsStringSync(
          jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
      final backupA = '${root.path}/throw_a.picadata';
      await exportDataToFile(false, backupA);

      File('${App.dataPath}/comic_source/cust_auth.data')
          .writeAsStringSync(jsonEncode({'account': null}));
      await ComicSource.reload();

      final loginFuture = ComicSource.find('cust_auth')!.login('bad', 'pwd');
      await started.future;
      final restoreFuture = importBackup(backupA, manual: true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      release.complete();

      final loginRes = await loginFuture.timeout(const Duration(seconds: 5));
      expect(loginRes.error, isTrue);
      await restoreFuture.timeout(const Duration(seconds: 5));
      expect(ComicSource.find('cust_auth')!.data['account'], ['A', 'passA']);
    });

    testWidgets('closing login page mid-login does not deadlock waiting restore',
        (tester) async {
      late HttpServer server;
      late String origin;
      late Completer<void> started;
      late Completer<void> release;
      final backupOut = '${root.path}/close_page_out.picadata';
      await tester.runAsync(() async {
        started = Completer<void>();
        release = Completer<void>();
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        origin = 'http://127.0.0.1:${server.port}';
        server.listen((req) async {
          await req.drain<void>();
          if (!started.isCompleted) started.complete();
          await release.future;
          req.response.write(jsonEncode({'token': 'tok_ui'}));
          await req.response.close();
        });
        File('${App.dataPath}/comic_source/cust_auth.js')
            .writeAsStringSync(makeSourceScript(origin));
        File('${App.dataPath}/comic_source/cust_auth.data')
            .writeAsStringSync(jsonEncode({'account': null}));
        await exportDataToFile(false, backupOut);
        await ComicSource.reload();
      });
      addTearDown(() => tester.runAsync(() => server.close(force: true)));

      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (_, child) => OverlayWidget(child!),
          home: const AccountsPage()));
      await tester.tap(find.text('登录'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).at(0), 'userB');
      await tester.enterText(find.byType(TextField).at(1), 'passB');
      final submit =
          tester.widget<Button>(find.widgetWithText(Button, '继续')).onPressed!;
      await tester.runAsync(() async {
        submit();
        await started.future.timeout(const Duration(seconds: 5));
      });

      // User closes the login page while login is still pending.
      await tester.pumpWidget(const SizedBox.shrink());

      // Restore waits for the orphaned login, then succeeds cleanly.
      await tester.runAsync(() async {
        final restoreFuture = importBackup(backupOut, manual: true);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        release.complete();
        await restoreFuture.timeout(const Duration(seconds: 5));
      });
      expect(tester.takeException(), isNull);
      expect(ComicSource.find('cust_auth')!.isLogin, isFalse);
      expect(ComicSource.find('cust_auth')!.data['token'], isNull);
    });
  });
}
