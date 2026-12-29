@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/built_in/ht_manga.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/accounts_page.dart';
import 'package:pica_comic/pages/ehentai/eh_login_page.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';
import 'package:pica_comic/tools/io_tools.dart';

import '../fake_webdav.dart';

class _RedirectHttpOverrides extends HttpOverrides {
  _RedirectHttpOverrides(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _RedirectHttpClient(super.createHttpClient(context), port);
}

class _RedirectHttpClient implements HttpClient {
  _RedirectHttpClient(this._inner, this.port);
  final HttpClient _inner;
  final int port;

  Uri _rewrite(Uri url) => url.host == InternetAddress.loopbackIPv4.address
      ? url
      : Uri(
          scheme: 'http',
          host: InternetAddress.loopbackIPv4.address,
          port: port,
          path: url.path,
          query: url.hasQuery ? url.query : null,
        );

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, _rewrite(url));
  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);
  @override
  void close({bool force = false}) => _inner.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      Function.apply(_inner.noSuchMethod, [invocation]);
  @override
  bool get autoUncompress => _inner.autoUncompress;
  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;
  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;
  @override
  Duration get idleTimeout => _inner.idleTimeout;
  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;
  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;
  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? value) => _inner.userAgent = value;
  @override
  set badCertificateCallback(
          bool Function(X509Certificate cert, String host, int port)? cb) =>
      _inner.badCertificateCallback = cb;
  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;
}

final class _FailSettingsWriteOverrides extends IOOverrides {
  bool _failed = false;

  @override
  File createFile(String path) => _FailSettingsFile(super.createFile(path), (p) {
        if (!_failed && p.replaceAll('\\', '/').endsWith('/settings')) {
          _failed = true;
          throw const FileSystemException('Simulated settings write failure');
        }
      });
}

class _FailSettingsFile implements File {
  _FailSettingsFile(this._inner, this._beforeWrite);
  final File _inner;
  final void Function(String path) _beforeWrite;

  @override
  Future<File> writeAsString(String contents,
      {FileMode mode = FileMode.write,
      Encoding encoding = utf8,
      bool flush = false}) {
    _beforeWrite(_inner.path);
    return _inner.writeAsString(contents,
        mode: mode, encoding: encoding, flush: flush);
  }

  @override
  void writeAsStringSync(String contents,
      {FileMode mode = FileMode.write,
      Encoding encoding = utf8,
      bool flush = false}) {
    _beforeWrite(_inner.path);
    _inner.writeAsStringSync(contents,
        mode: mode, encoding: encoding, flush: flush);
  }

  @override
  File renameSync(String newPath) {
    _beforeWrite(newPath);
    return _inner.renameSync(newPath);
  }

  @override
  Future<File> rename(String newPath) {
    _beforeWrite(newPath);
    return _inner.rename(newPath);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      Function.apply(_inner.noSuchMethod, [invocation]);

  @override
  String get path => _inner.path;
  @override
  Uri get uri => _inner.uri;
  @override
  File get absolute => _inner.absolute;
  @override
  Directory get parent => _inner.parent;
  @override
  bool get isAbsolute => _inner.isAbsolute;
  @override
  bool existsSync() => _inner.existsSync();
  @override
  Future<bool> exists() => _inner.exists();
  @override
  void createSync({bool recursive = false, bool exclusive = false}) =>
      _inner.createSync(recursive: recursive, exclusive: exclusive);
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) =>
      _inner.create(recursive: recursive, exclusive: exclusive);
  @override
  void deleteSync({bool recursive = false}) =>
      _inner.deleteSync(recursive: recursive);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _inner.delete(recursive: recursive);
  @override
  File copySync(String newPath) => _inner.copySync(newPath);
  @override
  Future<File> copy(String newPath) => _inner.copy(newPath);
  @override
  int lengthSync() => _inner.lengthSync();
  @override
  Future<int> length() => _inner.length();
  @override
  String readAsStringSync({Encoding encoding = utf8}) =>
      _inner.readAsStringSync(encoding: encoding);
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _inner.readAsString(encoding: encoding);
  @override
  Uint8List readAsBytesSync() => _inner.readAsBytesSync();
  @override
  Future<Uint8List> readAsBytes() => _inner.readAsBytes();
  @override
  void writeAsBytesSync(List<int> bytes,
      {FileMode mode = FileMode.write, bool flush = false}) =>
      _inner.writeAsBytesSync(bytes, mode: mode, flush: flush);
  @override
  Future<File> writeAsBytes(List<int> bytes,
      {FileMode mode = FileMode.write, bool flush = false}) =>
      _inner.writeAsBytes(bytes, mode: mode, flush: flush);
  @override
  FileStat statSync() => _inner.statSync();
  @override
  Future<FileStat> stat() => _inner.stat();
  @override
  String resolveSymbolicLinksSync() => _inner.resolveSymbolicLinksSync();
  @override
  Future<String> resolveSymbolicLinks() => _inner.resolveSymbolicLinks();
}

String _customScript(
  String origin,
  String key,
  String className, {
  bool setCookieOnEp = false,
  bool deleteCookieOnEp = false,
  bool saveDataOnEp = false,
}) {
  return '''
class $className extends ComicSource {
  name = "$key";
  key = "$key";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  url = "https://example.invalid/$key.js";
  account = {
    login: async (account, pwd) => {
      let res = await Network.post("$origin/login/$key", {
        "Content-Type": "application/json"
      }, JSON.stringify({ account, pwd }));
      if (res.status !== 200) throw "login rejected";
      let body = JSON.parse(res.body);
      await this.saveData("token", body.token);
      return "ok";
    },
    logout: () => {
      this.deleteData("token");
      Network.deleteCookies("$origin");
    },
  };
  comic = {
    loadEp: async (comicId, epId) => {
      let res = await Network.get("$origin/ep/$key");
      let body = JSON.parse(res.body);
      ${saveDataOnEp ? 'await this.saveData("lastEp", body.tag);' : ''}
      ${setCookieOnEp ? 'Network.setCookies("$origin", [Cookie("sid", body.cookie)]);' : ''}
      ${deleteCookieOnEp ? 'Network.deleteCookies("$origin");' : ''}
      return { images: body.images };
    },
    sendComment: async (id, subId, content, replyTo) => {
      let token = this.loadData("token") || "";
      let res = await Network.post("$origin/comment/$key", {
        "Content-Type": "application/json",
        "X-Token": token
      }, JSON.stringify({ id, content }));
      if (res.status === 401) throw "Login expired";
      if (res.status !== 200) throw "comment failed";
      return "ok";
    },
  };
  favorites = {
    multiFolder: false,
    addOrDelFavorite: async (comicId, folderId, isAdding) => {
      let token = this.loadData("token") || "";
      let res = await Network.post("$origin/fav/$key", {
        "Content-Type": "application/json",
        "X-Token": token
      }, JSON.stringify({ comicId, isAdding }));
      if (res.status === 401) throw "Login expired";
      if (res.status !== 200) throw "fav failed";
      return "ok";
    },
    loadComics: async (page, folder) => {
      let token = this.loadData("token") || "";
      let res = await Network.get("$origin/favs/$key", { "X-Token": token });
      if (res.status === 401) throw "Login expired";
      return { comics: [], maxPage: 1 };
    },
  };
}
''';
}

void main() {
  late Directory root;
  late SingleInstanceCookieJar jar;
  HttpOverrides? prevHttp;

  Future<void> resetEnv() async {
    final dir = Directory('${App.dataPath}/comic_source');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    appdata.settings[82] = '000000';
    appdata.settings[46] = '1';
    ComicSource.sources = [];
    for (final b in ComicSource.builtIn) {
      b.cancelLogin();
      b.data = {};
    }
    PicacgNetwork.cache = null;
    EhNetwork.cache = null;
    JmNetwork.cache = null;
    HtmangaNetwork.syncSession();
    NhentaiNetwork().logged = false;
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
    await DownloadManager().init();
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

  group('Pre-audit 5 must-fix + 3 suggestion repros', () {
    test('Must-Fix 1A: Custom relogin during restore fails immediately and never overwrites restored account',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final busyStarted = Completer<void>();
      final releaseBusy = Completer<void>();
      final targetLogins = <String>[];

      server.listen((req) async {
        final raw = await utf8.decoder.bind(req).join();
        final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
        if (req.uri.path == '/login/s_busy') {
          if (!busyStarted.isCompleted) busyStarted.complete();
          await releaseBusy.future;
          req.response.write(jsonEncode({'token': 'busy_tok'}));
        } else if (req.uri.path == '/login/s_target') {
          targetLogins.add(body['account'] as String);
          req.response.write(jsonEncode({'token': 'tok_${body['account']}'}));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/s_busy.js')
          .writeAsStringSync(_customScript(origin, 's_busy', 'SBusy1a'));
      File('${App.dataPath}/comic_source/s_target.js')
          .writeAsStringSync(_customScript(origin, 's_target', 'STarget1a'));
      File('${App.dataPath}/comic_source/s_target.data').writeAsStringSync(
          jsonEncode({'account': ['userA', 'passA'], 'token': 'tok_userA'}));
      appdata.settings[46] = '10';
      await appdata.writeData(false);
      final backupA = '${root.path}/mf1a.picadata';
      await exportDataToFile(false, backupA);

      File('${App.dataPath}/comic_source/s_target.data').writeAsStringSync(
          jsonEncode({'account': ['userB', 'passB'], 'token': 'tok_userB'}));
      appdata.settings[46] = '5';
      await appdata.writeData(false);
      await ComicSource.reload();

      final busyFuture = ComicSource.find('s_busy')!.login('u', 'p');
      await busyStarted.future;
      final restoreFuture = importBackup(backupA, manual: true);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Trigger relogin (same call as AccountsPage "重新登录") during restore.
      final reloginRes = await ComicSource.find('s_target')!
          .login('userB', 'passB')
          .timeout(const Duration(seconds: 2));
      expect(reloginRes.error, isTrue);
      expect(reloginRes.errorMessage, '正在恢复数据，请稍后再试');

      releaseBusy.complete();
      await busyFuture;
      await restoreFuture;

      expect(targetLogins, isEmpty);
      expect(ComicSource.find('s_target')!.data['account'], ['userA', 'passA']);
      final disk = jsonDecode(
          File('${App.dataPath}/comic_source/s_target.data').readAsStringSync());
      expect(disk['account'], ['userA', 'passA']);
    });

    testWidgets(
        'Must-Fix 1B: Closing custom login page while restore runs never replays login after restore',
        (tester) async {
      HttpServer? server;
      try {
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final origin = 'http://127.0.0.1:${server!.port}';
          final busyStarted = Completer<void>();
          final releaseBusy = Completer<void>();
          final targetLogins = <String>[];

          server!.listen((req) async {
            final raw = await utf8.decoder.bind(req).join();
            final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
            if (req.uri.path == '/login/s_busy') {
              if (!busyStarted.isCompleted) busyStarted.complete();
              await releaseBusy.future;
              req.response.write(jsonEncode({'token': 'busy_tok'}));
            } else if (req.uri.path == '/login/s_target') {
              targetLogins.add(body['account'] as String);
              req.response.write(jsonEncode({'token': 'tok_${body['account']}'}));
            } else {
              req.response.statusCode = 404;
            }
            await req.response.close();
          });

          File('${App.dataPath}/comic_source/s_busy.js')
              .writeAsStringSync(_customScript(origin, 's_busy', 'SBusy1b'));
          File('${App.dataPath}/comic_source/s_target.js')
              .writeAsStringSync(_customScript(origin, 's_target', 'STarget1b'));
          File('${App.dataPath}/comic_source/s_target.data').writeAsStringSync(
              jsonEncode({'account': ['userA', 'passA'], 'token': 'tok_userA'}));
          appdata.settings[46] = '10';
          await appdata.writeData(false);
          final backupA = '${root.path}/mf1b.picadata';
          await exportDataToFile(false, backupA);

          File('${App.dataPath}/comic_source/s_target.data').deleteSync();
          await ComicSource.reload();

          // Open login page before restore starts, then start restore before submitting.
          await tester.pumpWidget(MaterialApp(
              navigatorKey: App.navigatorKey,
              builder: (_, child) => OverlayWidget(child!),
              home: const AccountsPage()));
          await tester.pump();
          await tester.tap(find.text('登录').last);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          final busyFuture = ComicSource.find('s_busy')!.login('u', 'p');
          await busyStarted.future;
          final restoreFuture = importBackup(backupA, manual: true);
          await Future<void>.delayed(const Duration(milliseconds: 50));

          await tester.enterText(find.byType(TextField).at(0), 'userB');
          await tester.enterText(find.byType(TextField).at(1), 'passB');
          await tester.tap(find.text('继续'));
          await tester.pump();

          final nav = tester.state<NavigatorState>(find.byType(Navigator));
          nav.pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          releaseBusy.complete();
          await busyFuture;
          await restoreFuture;
          await Future<void>.delayed(const Duration(milliseconds: 100));

          expect(targetLogins, isEmpty);
          expect(ComicSource.find('s_target')!.data['account'], ['userA', 'passA']);
        });
      } finally {
        await tester.runAsync(() async => await server?.close(force: true));
      }
    });

    test('Must-Fix 2: Stale JS Network.setCookies and deleteCookies after restore cannot pollute restored cookies.db',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final setStarted = Completer<void>();
      final setRelease = Completer<void>();
      final delStarted = Completer<void>();
      final delRelease = Completer<void>();

      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/ep/s_set') {
          if (!setStarted.isCompleted) setStarted.complete();
          await setRelease.future;
          req.response.write(jsonEncode({'cookie': 'stale_B', 'images': ['https://img/1.jpg']}));
        } else if (req.uri.path == '/ep/s_del') {
          if (!delStarted.isCompleted) delStarted.complete();
          await delRelease.future;
          req.response.write(jsonEncode({'images': ['https://img/2.jpg']}));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/s_set.js').writeAsStringSync(
          _customScript(origin, 's_set', 'SSet2', setCookieOnEp: true));
      File('${App.dataPath}/comic_source/s_del.js').writeAsStringSync(
          _customScript(origin, 's_del', 'SDel2', deleteCookieOnEp: true));
      jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'restored_A')]);
      appdata.settings[46] = '10';
      await appdata.writeData(false);
      final backupA = '${root.path}/mf2.picadata';
      await exportDataToFile(false, backupA);

      jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'old_B')]);
      await ComicSource.reload();

      final setFuture = ComicSource.find('s_set')!.loadComicPages!('c1', 'e1');
      final delFuture = ComicSource.find('s_del')!.loadComicPages!('c2', 'e2');
      await setStarted.future;
      await delStarted.future;

      await importBackup(backupA, manual: true);
      expect(jar.loadForRequestCookieHeader(Uri.parse(origin)), contains('sid=restored_A'));

      setRelease.complete();
      delRelease.complete();
      final setRes = await setFuture;
      final delRes = await delFuture;

      expect(setRes.error, isFalse);
      expect(delRes.error, isFalse);
      expect(jar.loadForRequestCookieHeader(Uri.parse(origin)), contains('sid=restored_A'));
      expect(jar.loadForRequestCookieHeader(Uri.parse(origin)), isNot(contains('stale_B')));
    });

    test('Must-Fix 3: Stale JS save_data when source removed by restore returns quietly without StateError',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final epStarted = Completer<void>();
      final releaseEp = Completer<void>();

      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/ep/s_ep') {
          if (!epStarted.isCompleted) epStarted.complete();
          await releaseEp.future;
          req.response.write(jsonEncode({'tag': 'ep1', 'images': ['https://img/1.jpg']}));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/s_other.js')
          .writeAsStringSync(_customScript(origin, 's_other', 'SOther3'));
      appdata.settings[46] = '10';
      await appdata.writeData(false);
      final backupNoEp = '${root.path}/mf3.picadata';
      await exportDataToFile(false, backupNoEp);
      File('${App.dataPath}/comic_source/s_other.js').deleteSync();

      File('${App.dataPath}/comic_source/s_ep.js').writeAsStringSync(
          _customScript(origin, 's_ep', 'SEp3', saveDataOnEp: true));
      await ComicSource.reload();

      final epFuture = ComicSource.find('s_ep')!.loadComicPages!('c1', 'e1');
      await epStarted.future;

      await importBackup(backupNoEp, manual: true);
      expect(ComicSource.find('s_ep'), isNull);

      releaseEp.complete();
      final res = await epFuture;
      expect(res.error, isFalse, reason: res.errorMessage);
      expect(res.data, ['https://img/1.jpg']);
    });

    testWidgets(
        'Must-Fix 4: EH validateCookies finishing after restore never corrupts restored ehentai.data["name"]',
        (tester) async {
      HttpServer? server;
      try {
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final validateStarted = Completer<void>();
          final releaseValidate = Completer<void>();

          server!.listen((req) async {
            await req.drain<void>();
            if (req.uri.path == '/home.php') {
              if (!validateStarted.isCompleted) validateStarted.complete();
              await releaseValidate.future;
              req.response
                ..statusCode = 200
                ..write('<html>ok</html>');
            } else {
              req.response.statusCode = 404;
            }
            await req.response.close();
          });

          await HttpOverrides.runZoned(() async {
            appdata.settings[82] = '111111';
            appdata.settings[46] = '10';
            await appdata.writeData(false);
            File('${App.dataPath}/comic_source/ehentai.data').writeAsStringSync(
                jsonEncode({'account': 'ok', 'name': 'Alice'}));
            jar.saveFromResponse(Uri.https('e-hentai.org', '/'), [
              Cookie('ipb_member_id', '111')..domain = '.e-hentai.org',
              Cookie('ipb_pass_hash', 'hashA')..domain = '.e-hentai.org',
            ]);
            final backupAlice = '${root.path}/mf4.picadata';
            await exportDataToFile(false, backupAlice);

            File('${App.dataPath}/comic_source/ehentai.data').deleteSync();
            jar.deleteAll();
            await ComicSource.reload();

            await tester.pumpWidget(MaterialApp(
                navigatorKey: App.navigatorKey,
                builder: (_, child) => OverlayWidget(child!),
                home: const EhLoginPage()));
            await tester.pump();
            await tester.enterText(find.byType(TextField).at(0), '222');
            await tester.enterText(find.byType(TextField).at(1), 'hashB');
            await tester.tap(find.widgetWithText(FilledButton, '登录'));
            await tester.pump();

            await validateStarted.future;
            final restoreFuture = importBackup(backupAlice, manual: true);
            await Future<void>.delayed(const Duration(milliseconds: 50));

            releaseValidate.complete();
            await restoreFuture;
            await Future<void>.delayed(const Duration(milliseconds: 100));

            expect(ehentai.data['name'], 'Alice');
            expect(ehentai.isLogin, isTrue);
            final disk = jsonDecode(
                File('${App.dataPath}/comic_source/ehentai.data').readAsStringSync());
            expect(disk['name'], 'Alice');
          }, createHttpClient: (ctx) => _RedirectHttpOverrides(server!.port).createHttpClient(ctx));
        });
      } finally {
        await tester.runAsync(() async => await server?.close(force: true));
      }
    });

    test('Must-Fix 5: Built-in PicACG login and updateProfile during restore fail immediately with restoring message',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final busyStarted = Completer<void>();
      final releaseBusy = Completer<void>();
      var picaCalls = 0;

      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/login/s_busy') {
          if (!busyStarted.isCompleted) busyStarted.complete();
          await releaseBusy.future;
          req.response.write(jsonEncode({'token': 'busy'}));
        } else if (req.uri.path == '/auth/sign-in') {
          picaCalls++;
          req.response.write(jsonEncode({
            'code': 200,
            'message': 'success',
            'data': {'token': 'tok_new'}
          }));
        } else if (req.uri.path == '/users/profile') {
          picaCalls++;
          req.response.write(jsonEncode({
            'code': 200,
            'message': 'success',
            'data': {
              'user': {
                '_id': '1',
                'email': 'u@e.com',
                'exp': 1,
                'level': 1,
                'name': 'U',
                'title': 'T',
                'isPunched': false,
                'slogan': '',
                'character': ''
              }
            }
          }));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      await HttpOverrides.runZoned(() async {
        File('${App.dataPath}/comic_source/s_busy.js')
            .writeAsStringSync(_customScript(origin, 's_busy', 'SBusy5'));
        appdata.settings[82] = '111111';
        appdata.settings[46] = '10';
        await appdata.writeData(false);
        final backupLoggedOut = '${root.path}/mf5.picadata';
        await exportDataToFile(false, backupLoggedOut);

        File('${App.dataPath}/comic_source/picacg.data').writeAsStringSync(
            jsonEncode({'account': ['old', 'p'], 'token': 'tok_old'}));
        await ComicSource.reload();

        final busyFuture = ComicSource.find('s_busy')!.login('u', 'p');
        await busyStarted.future;
        final restoreFuture = importBackup(backupLoggedOut, manual: true);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final loginRes = await picacg
            .login('new@e.com', 'pwd')
            .timeout(const Duration(seconds: 2));
        final profileRes = await PicacgNetwork()
            .updateProfile()
            .timeout(const Duration(seconds: 2));
        final jmRes = await jm
            .login('jm_new', 'pwd')
            .timeout(const Duration(seconds: 2));
        final htRes = await htManga
            .login('ht_new', 'pwd')
            .timeout(const Duration(seconds: 2));

        expect(loginRes.error, isTrue);
        expect(loginRes.errorMessage, '正在恢复数据，请稍后再试');
        expect(profileRes.error, isTrue);
        expect(profileRes.errorMessage, '正在恢复数据，请稍后再试');
        expect(jmRes.error, isTrue);
        expect(jmRes.errorMessage, '正在恢复数据，请稍后再试');
        expect(htRes.error, isTrue);
        expect(htRes.errorMessage, '正在恢复数据，请稍后再试');
        expect(picaCalls, 0);

        releaseBusy.complete();
        await busyFuture;
        await restoreFuture;
        expect(picacg.isLogin, isFalse);
      }, createHttpClient: (ctx) => _RedirectHttpOverrides(server.port).createHttpClient(ctx));
    });

    test('Suggestion 1: Built-in login/logout/infoItems and custom logout do not crash when ComicSource.sources is cleared',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      File('${App.dataPath}/comic_source/s_out.js')
          .writeAsStringSync(_customScript(origin, 's_out', 'SOut1'));
      appdata.settings[82] = '111111';
      await ComicSource.reload();
      final custom = ComicSource.find('s_out')!;

      ComicSource.sources.clear();
      JsEngine().runCode('ComicSource.sources = {};');

      expect(() => picacg.account!.logout(), returnsNormally);
      expect(() => ehentai.account!.logout(), returnsNormally);
      expect(() => htManga.account!.logout(), returnsNormally);
      expect(() => custom.account!.logout(), returnsNormally);
      expect(() => jm.account!.infoItems.first.data!(), returnsNormally);
      final res = await picacg.login('u', 'p');
      expect(res.error, isTrue);
    });

    test('Suggestion 2: keepSettings source merge waits on active custom login instead of aborting it mid-flight',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final loginStarted = Completer<void>();
      final releaseLogin = Completer<void>();

      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/login/s_active') {
          if (!loginStarted.isCompleted) loginStarted.complete();
          await releaseLogin.future;
          req.response.write(jsonEncode({'token': 'tok_ok'}));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/s_extra.js')
          .writeAsStringSync(_customScript(origin, 's_extra', 'SExtra2'));
      appdata.settings[46] = '1';
      await appdata.writeData(false);
      final backupExtra = '${root.path}/sug2.picadata';
      await exportDataToFile(false, backupExtra);

      File('${App.dataPath}/comic_source/s_extra.js').deleteSync();
      File('${App.dataPath}/comic_source/s_active.js')
          .writeAsStringSync(_customScript(origin, 's_active', 'SActive2'));
      await ComicSource.reload();

      final loginFuture = ComicSource.find('s_active')!.login('alice', 'secret');
      await loginStarted.future;

      var importDoneBeforeRelease = false;
      final importFuture = importBackup(backupExtra, keepSettings: true).then((_) {
        importDoneBeforeRelease = !releaseLogin.isCompleted;
      });
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(importDoneBeforeRelease, isFalse);

      releaseLogin.complete();
      await importFuture;
      final loginRes = await loginFuture;

      expect(loginRes.success, isTrue, reason: loginRes.errorMessage);
      expect(ComicSource.find('s_active')!.isLogin, isTrue);
      expect(ComicSource.find('s_extra'), isNotNull);
    });

    testWidgets(
        'Suggestion 3: Built-in source toggle is blocked during restore without corrupting settings or locking switch',
        (tester) async {
      HttpServer? server;
      try {
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final origin = 'http://127.0.0.1:${server!.port}';
          final busyStarted = Completer<void>();
          final releaseBusy = Completer<void>();

          server!.listen((req) async {
            await req.drain<void>();
            if (req.uri.path == '/login/s_busy') {
              if (!busyStarted.isCompleted) busyStarted.complete();
              await releaseBusy.future;
              req.response.write(jsonEncode({'token': 'busy'}));
            } else {
              req.response.statusCode = 404;
            }
            await req.response.close();
          });

          File('${App.dataPath}/comic_source/s_busy.js')
              .writeAsStringSync(_customScript(origin, 's_busy', 'SBusy3'));
          appdata.settings[82] = '111111';
          appdata.settings[46] = '10';
          await appdata.writeData(false);
          final backup = '${root.path}/sug3.picadata';
          await exportDataToFile(false, backup);
          await ComicSource.reload();

          await tester.pumpWidget(MaterialApp(
            navigatorKey: App.navigatorKey,
            builder: (_, child) => OverlayWidget(child!),
            home: const Scaffold(
              body: SingleChildScrollView(child: ComicSourceSettings()),
            ),
          ));
          await tester.pump();

          final busyFuture = ComicSource.find('s_busy')!.login('u', 'p');
          await busyStarted.future;
          final restoreFuture = importBackup(backup, manual: true);
          await Future<void>.delayed(const Duration(milliseconds: 50));

          // Tap first built-in switch (picacg) during restore -> must be rejected!
          await tester.tap(find.byType(Switch).first);
          await tester.pump();
          expect(appdata.appSettings.isComicSourceEnabled('picacg'), isTrue);
          expect(ComicSource.find('picacg'), isNotNull);

          releaseBusy.complete();
          await busyFuture;
          await restoreFuture;
          await tester.pump();

          // Switch must still work after restore completes (not stuck in isLoading).
          await tester.tap(find.byType(Switch).first);
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(appdata.appSettings.isComicSourceEnabled('picacg'), isFalse);
          expect(ComicSource.find('picacg'), isNull);
        });
      } finally {
        await tester.runAsync(() async => await server?.close(force: true));
      }
    });
  });

  group('Cross-matrix: operations x (manual, background sync, rollback)', () {
    for (final mode in const ['manual', 'background', 'rollback']) {
      test('[$mode] in-flight login + concurrent new login/relogin/logout/fav/comment/loadEp maintain consistency',
          () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final origin = 'http://127.0.0.1:${server.port}';
        final busyStarted = Completer<void>();
        final releaseBusy = Completer<void>();
        final epStarted = Completer<void>();
        final releaseEp = Completer<void>();
        final favTokens = <String?>[];
        final commentTokens = <String?>[];

        server.listen((req) async {
          final raw = await utf8.decoder.bind(req).join();
          if (req.uri.path == '/login/s_busy') {
            if (!busyStarted.isCompleted) busyStarted.complete();
            await releaseBusy.future;
            req.response.write(jsonEncode({'token': 'busy_done'}));
          } else if (req.uri.path == '/login/s_main') {
            final body = jsonDecode(raw) as Map<String, dynamic>;
            req.response
              ..cookies.add(Cookie('sid', 'sess_${body['account']}'))
              ..write(jsonEncode({'token': 'tok_${body['account']}'}));
          } else if (req.uri.path == '/ep/s_main') {
            if (!epStarted.isCompleted) epStarted.complete();
            await releaseEp.future;
            req.response.write(jsonEncode({
              'cookie': 'stale_ep_cookie',
              'tag': 'stale_ep_tag',
              'images': ['$origin/page1.png'],
            }));
          } else if (req.uri.path == '/fav/s_main') {
            favTokens.add(req.headers.value('x-token'));
            req.response.statusCode = 401;
          } else if (req.uri.path == '/comment/s_main') {
            commentTokens.add(req.headers.value('x-token'));
            req.response.statusCode = 401;
          } else {
            req.response.statusCode = 404;
          }
          await req.response.close();
        });

        // Export Backup A (version 20): s_main = A, cookie = sess_A
        File('${App.dataPath}/comic_source/s_busy.js')
            .writeAsStringSync(_customScript(origin, 's_busy', 'SBusyM_$mode'));
        File('${App.dataPath}/comic_source/s_main.js').writeAsStringSync(
            _customScript(origin, 's_main', 'SMainM_$mode',
                setCookieOnEp: true, saveDataOnEp: true));
        File('${App.dataPath}/comic_source/s_main.data').writeAsStringSync(
            jsonEncode({'account': ['acctA', 'passA'], 'token': 'tok_A'}));
        jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'sess_A')]);
        appdata.settings[46] = '20';
        await appdata.writeData(false);
        final backupA = '${root.path}/matrix_${mode}_A.picadata';
        await exportDataToFile(false, backupA, version: 20);

        // Local state = B (version 10): s_main = B, cookie = sess_B
        File('${App.dataPath}/comic_source/s_main.data').writeAsStringSync(
            jsonEncode({'account': ['acctB', 'passB'], 'token': 'tok_B'}));
        jar.deleteAll();
        jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'sess_B')]);
        appdata.settings[46] = '10';
        await appdata.writeData(false);
        await ComicSource.reload();

        // Start in-flight login on s_busy (already running before restore)
        // and in-flight loadEp on s_main (non-login).
        final busyFuture = ComicSource.find('s_busy')!.login('u', 'p');
        final epFuture = ComicSource.find('s_main')!.loadComicPages!('c1', 'e1');
        await busyStarted.future;
        await epStarted.future;

        // Start restore according to mode.
        FakeWebdav? dav;
        Future<void> restoreFuture;
        if (mode == 'manual') {
          restoreFuture = importBackup(backupA, manual: true).then((_) {});
        } else if (mode == 'background') {
          resetSync();
          dav = FakeWebdav();
          await dav.start();
          addTearDown(dav.stop);
          dav.files['/20.picadata'] = File(backupA).readAsBytesSync();
          appdata.settings[45] = dav.config;
          restoreFuture = Webdav.downloadData().then((ok) {
            expect(ok, isTrue);
          });
        } else {
          restoreFuture = IOOverrides.runWithIOOverrides(
            () => importBackup(backupA, manual: true).then(
              (_) => fail('Expected rollback failure'),
              onError: (_) {},
            ),
            _FailSettingsWriteOverrides(),
          );
        }

        // Wait until restore reaches gate.
        await Future<void>.delayed(const Duration(milliseconds: 80));

        // Fire new operations during restore: login, relogin, fav (401), comment (401).
        final newLogin = await ComicSource.find('s_main')!
            .login('acctC', 'passC')
            .timeout(const Duration(seconds: 2));
        expect(newLogin.error, isTrue);
        expect(newLogin.errorMessage, '正在恢复数据，请稍后再试');

        final newRelogin = await ComicSource.find('s_main')!
            .reLogin()
            .timeout(const Duration(seconds: 2));
        expect(newRelogin, isFalse);

        final favRes = await ComicSource.find('s_main')!
            .favoriteData!
            .addOrDelFavorite!('1', '', true)
            .timeout(const Duration(seconds: 2));
        expect(favRes.error, isTrue);

        final commentRes = await ComicSource.find('s_main')!
            .sendCommentFunc!('1', null, 'hi', null)
            .timeout(const Duration(seconds: 2));
        expect(commentRes.error, isTrue);

        // Release in-flight busy login so restore completes / rolls back.
        releaseBusy.complete();
        await busyFuture.timeout(const Duration(seconds: 5));
        await restoreFuture.timeout(const Duration(seconds: 10));

        // Release stale pre-restore loadEp -> must still return images, must NOT write cookie/data!
        releaseEp.complete();
        final epRes = await epFuture.timeout(const Duration(seconds: 5));
        expect(epRes.error, isFalse, reason: epRes.errorMessage);
        expect(epRes.data, ['$origin/page1.png']);

        // Verify expected account, memory == disk, and cookie consistency!
        final expectedAcct = mode == 'rollback' ? ['acctB', 'passB'] : ['acctA', 'passA'];
        final expectedTok = mode == 'rollback' ? 'tok_B' : 'tok_A';
        final expectedSid = mode == 'rollback' ? 'sid=sess_B' : 'sid=sess_A';

        final current = ComicSource.find('s_main')!;
        expect(current.data['account'], expectedAcct);
        expect(current.data['token'], expectedTok);
        expect(current.data['lastEp'], isNull);

        final disk = jsonDecode(
            File('${App.dataPath}/comic_source/s_main.data').readAsStringSync());
        expect(disk['account'], expectedAcct);
        expect(disk['token'], expectedTok);
        expect(disk['lastEp'], isNull);

        final cookieHeader = jar.loadForRequestCookieHeader(Uri.parse(origin));
        expect(cookieHeader, contains(expectedSid));
        expect(cookieHeader, isNot(contains('stale_ep_cookie')));

        // Neither fav nor comment replayed under the new account!
        expect(favTokens, ['tok_B']);
        expect(commentTokens, ['tok_B']);
      });

      test('[$mode] built-in sources: in-flight login, concurrent ops, stale EH favoriteNames & logout maintain consistency',
          () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final picaLoginStarted = Completer<void>();
        final picaLoginRelease = Completer<void>();
        final ehFavStarted = Completer<void>();
        final ehFavRelease = Completer<void>();

        server.listen((req) async {
          await req.drain<void>();
          if (req.uri.path == '/auth/sign-in') {
            if (!picaLoginStarted.isCompleted) picaLoginStarted.complete();
            await picaLoginRelease.future;
            req.response.write(jsonEncode({
              'code': 200,
              'message': 'success',
              'data': {'token': 'tok_in_flight'}
            }));
          } else if (req.uri.path == '/users/profile') {
            req.response.write(jsonEncode({
              'code': 200,
              'message': 'success',
              'data': {
                'user': {
                  '_id': 'idB',
                  'email': 'b@e.com',
                  'exp': 1,
                  'level': 1,
                  'name': 'UserB',
                  'title': 'T',
                  'isPunched': false,
                  'slogan': '',
                  'character': ''
                }
              }
            }));
          } else if (req.uri.path == '/favorites.php') {
            if (!ehFavStarted.isCompleted) ehFavStarted.complete();
            await ehFavRelease.future;
            req.response.write(
                '<html><body>'
                '${List.generate(10, (i) => '<div class="fp"><div style="float:right">1</div><div>StaleFav$i</div></div>').join()}'
                '<table class="itg gltc"><tbody></tbody></table>'
                '</body></html>');
          } else {
            req.response.statusCode = 404;
          }
          await req.response.close();
        });

        await HttpOverrides.runZoned(() async {
          // Export Backup A (version 20): PicACG=A, EH=Alice with FavA, JM=jmA, HT=htA, NH=loggedIn
          appdata.settings[82] = '111111';
          appdata.settings[31] = 'http://127.0.0.1:${server.port}';
          appdata.settings[46] = '20';
          await appdata.writeData(false);
          File('${App.dataPath}/comic_source/picacg.data').writeAsStringSync(
              jsonEncode({'account': ['picaA', 'passA'], 'token': 'tok_A'}));
          File('${App.dataPath}/comic_source/ehentai.data').writeAsStringSync(
              jsonEncode({
            'account': 'ok',
            'name': 'Alice',
            'favoriteNames': List.generate(10, (i) => 'FavA$i'),
          }));
          File('${App.dataPath}/comic_source/jm.data').writeAsStringSync(
              jsonEncode({'account': ['jmA', 'passA'], 'name': 'jmA'}));
          File('${App.dataPath}/comic_source/htmanga.data').writeAsStringSync(
              jsonEncode({'account': ['htA', 'passA'], 'name': 'htA'}));
          File('${App.dataPath}/comic_source/nhentai.data')
              .writeAsStringSync(jsonEncode({'account': 'ok'}));
          jar.saveFromResponse(Uri.https('e-hentai.org', '/'), [
            Cookie('ipb_member_id', '100')..domain = '.e-hentai.org',
            Cookie('ipb_pass_hash', 'hashA')..domain = '.e-hentai.org',
          ]);
          jar.saveFromResponse(Uri.parse('https://nhentai.net'), [
            Cookie('sessionid', 'nh_A')..domain = '.nhentai.net',
          ]);
          final backupA = '${root.path}/builtin_matrix_${mode}_A.picadata';
          await exportDataToFile(false, backupA, version: 20);

          // Local state = B (version 10)
          File('${App.dataPath}/comic_source/picacg.data').writeAsStringSync(
              jsonEncode({'account': ['picaB', 'passB'], 'token': 'tok_B'}));
          File('${App.dataPath}/comic_source/ehentai.data').writeAsStringSync(
              jsonEncode({
            'account': 'ok',
            'name': 'Bob',
            'favoriteNames': List.generate(10, (i) => 'FavB$i'),
          }));
          File('${App.dataPath}/comic_source/jm.data').writeAsStringSync(
              jsonEncode({'account': ['jmB', 'passB'], 'name': 'jmB'}));
          File('${App.dataPath}/comic_source/htmanga.data').writeAsStringSync(
              jsonEncode({'account': ['htB', 'passB'], 'name': 'htB'}));
          File('${App.dataPath}/comic_source/nhentai.data')
              .writeAsStringSync(jsonEncode({'account': null}));
          jar.deleteAll();
          jar.saveFromResponse(Uri.https('e-hentai.org', '/'), [
            Cookie('ipb_member_id', '200')..domain = '.e-hentai.org',
            Cookie('ipb_pass_hash', 'hashB')..domain = '.e-hentai.org',
          ]);
          appdata.settings[46] = '10';
          await appdata.writeData(false);
          await ComicSource.reload();
          await NhentaiNetwork.syncSession();

          // Start in-flight PicACG login (holds SessionGate) + in-flight EH favorites fetch.
          final picaPending = picacg.reLogin();
          final ehFavFuture = EhNetwork().getGalleries(
              'https://e-hentai.org/favorites.php',
              favoritePage: true);
          await picaLoginStarted.future;
          await ehFavStarted.future;

          FakeWebdav? dav;
          Future<void> restoreFuture;
          if (mode == 'manual') {
            restoreFuture = importBackup(backupA, manual: true).then((_) {});
          } else if (mode == 'background') {
            resetSync();
            dav = FakeWebdav();
            await dav.start();
            addTearDown(dav.stop);
            dav.files['/20.picadata'] = File(backupA).readAsBytesSync();
            appdata.settings[45] = dav.config;
            restoreFuture = Webdav.downloadData().then((ok) {
              expect(ok, isTrue);
            });
          } else {
            restoreFuture = IOOverrides.runWithIOOverrides(
              () => importBackup(backupA, manual: true).then(
                (_) => fail('Expected rollback failure'),
                onError: (_) {},
              ),
              _FailSettingsWriteOverrides(),
            );
          }

          await Future<void>.delayed(const Duration(milliseconds: 80));

          // Concurrent new built-in operations must all reject immediately.
          expect((await jm.login('x', 'y')).errorMessage,
              SessionGate.restoringMessage);
          expect((await htManga.login('x', 'y')).errorMessage,
              SessionGate.restoringMessage);
          expect((await PicacgNetwork().updateProfile()).errorMessage,
              SessionGate.restoringMessage);
          expect(SessionGate.tryRunSync(() {}), isFalse);

          // Release in-flight PicACG login -> restore finishes or rolls back.
          picaLoginRelease.complete();
          await picaPending.timeout(const Duration(seconds: 5));
          await restoreFuture.timeout(const Duration(seconds: 10));

          // Release stale EH favorites response -> delivers galleries cleanly
          // without overwriting restored favoriteNames.
          ehFavRelease.complete();
          final ehRes = await ehFavFuture.timeout(const Duration(seconds: 5));
          expect(ehRes.error, isFalse, reason: ehRes.errorMessage);

          final expectA = mode != 'rollback';
          expect(picacg.data['account'],
              expectA ? ['picaA', 'passA'] : ['picaB', 'passB']);
          expect(jm.data['account'],
              expectA ? ['jmA', 'passA'] : ['jmB', 'passB']);
          expect(htManga.data['account'],
              expectA ? ['htA', 'passA'] : ['htB', 'passB']);
          expect(ehentai.data['name'], expectA ? 'Alice' : 'Bob');
          expect((ehentai.data['favoriteNames'] as List).first,
              expectA ? 'FavA0' : 'FavB0');
          expect(NhentaiNetwork().logged, expectA);

          // Verify disk matches memory after cold read.
          final picaDisk = jsonDecode(
              File('${App.dataPath}/comic_source/picacg.data')
                  .readAsStringSync());
          final ehDisk = jsonDecode(
              File('${App.dataPath}/comic_source/ehentai.data')
                  .readAsStringSync());
          expect(picaDisk['account'], picacg.data['account']);
          expect(ehDisk['name'], ehentai.data['name']);
          expect((ehDisk['favoriteNames'] as List).first,
              expectA ? 'FavA0' : 'FavB0');
          expect(SessionGate.isRestoring, isFalse);
        }, createHttpClient: (ctx) => _RedirectHttpOverrides(server.port).createHttpClient(ctx));
      });
    }

    test('Built-in login timeout aborts manual restore and background sync without touching disk',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final started = Completer<void>();
      final release = Completer<void>();
      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/auth/sign-in') {
          if (!started.isCompleted) started.complete();
          await release.future;
          req.response.write(jsonEncode({
            'code': 200,
            'message': 'success',
            'data': {'token': 'tok_done'}
          }));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      await HttpOverrides.runZoned(() async {
        appdata.settings[82] = '111111';
        appdata.settings[46] = '10';
        await appdata.writeData(false);
        File('${App.dataPath}/comic_source/picacg.data').writeAsStringSync(
            jsonEncode({'account': ['picaA', 'passA'], 'token': 'tok_A'}));
        final backupA = '${root.path}/builtin_timeout.picadata';
        await exportDataToFile(false, backupA, version: 10);

        final picaFile = File('${App.dataPath}/comic_source/picacg.data');
        picaFile.writeAsStringSync(
            jsonEncode({'account': ['picaB', 'passB'], 'token': 'tok_B'}));
        final beforeBytes = picaFile.readAsBytesSync();
        appdata.settings[46] = '5';
        await appdata.writeData(false);
        await ComicSource.reload();

        final prevTimeout = SessionGate.restoreWaitTimeout;
        SessionGate.restoreWaitTimeout = const Duration(milliseconds: 120);
        addTearDown(() => SessionGate.restoreWaitTimeout = prevTimeout);

        final pending = picacg.login('picaB', 'passB');
        await started.future;

        final manualOk = await importData(backupA, true);
        expect(manualOk, isFalse);
        expect(importMessage, contains('picacg'));
        expect(importMessage, contains('正在登录，请稍后再试'));
        expect(picaFile.readAsBytesSync(), beforeBytes);
        expect(SessionGate.isRestoring, isFalse);

        resetSync();
        final dav = FakeWebdav();
        await dav.start();
        addTearDown(dav.stop);
        dav.files['/10.picadata'] = File(backupA).readAsBytesSync();
        expect(await Webdav.downloadData(dav.config), isFalse);
        expect(picaFile.readAsBytesSync(), beforeBytes);

        release.complete();
        await pending;
        expect(await Webdav.downloadData(dav.config), isTrue);
        expect(picacg.data['account'], ['picaA', 'passA']);
      }, createHttpClient: (ctx) => _RedirectHttpOverrides(server.port).createHttpClient(ctx));
    });
  });
}
