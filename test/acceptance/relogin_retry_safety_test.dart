@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/tools/io_tools.dart';

import '../fake_webdav.dart';

final class _OnSourceSwapOverrides extends IOOverrides {
  _OnSourceSwapOverrides(this.onSwap);

  final void Function() onSwap;
  bool _fired = false;

  @override
  Directory createDirectory(String path) => _SwapWatchedDir(
        super.createDirectory(path),
        onRename: (to) {
          if (!_fired && to.replaceAll('\\', '/').endsWith('/comic_source')) {
            _fired = true;
            onSwap();
          }
        },
      );
}

class _SwapWatchedDir implements Directory {
  _SwapWatchedDir(this._inner, {required this.onRename});

  final Directory _inner;
  final void Function(String to) onRename;

  @override
  Directory renameSync(String newPath) {
    final res = _inner.renameSync(newPath);
    onRename(newPath);
    return res;
  }

  @override
  String get path => _inner.path;
  @override
  Uri get uri => _inner.uri;
  @override
  bool get isAbsolute => _inner.isAbsolute;
  @override
  Directory get absolute => _inner.absolute;
  @override
  Directory get parent => _inner.parent;
  @override
  bool existsSync() => _inner.existsSync();
  @override
  Future<bool> exists() => _inner.exists();
  @override
  void createSync({bool recursive = false}) =>
      _inner.createSync(recursive: recursive);
  @override
  Future<Directory> create({bool recursive = false}) =>
      _inner.create(recursive: recursive);
  @override
  Directory createTempSync([String? prefix]) => _inner.createTempSync(prefix);
  @override
  Future<Directory> createTemp([String? prefix]) => _inner.createTemp(prefix);
  @override
  void deleteSync({bool recursive = false}) =>
      _inner.deleteSync(recursive: recursive);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _inner.delete(recursive: recursive);
  @override
  List<FileSystemEntity> listSync(
          {bool recursive = false, bool followLinks = true}) =>
      _inner.listSync(recursive: recursive, followLinks: followLinks);
  @override
  Stream<FileSystemEntity> list(
          {bool recursive = false, bool followLinks = true}) =>
      _inner.list(recursive: recursive, followLinks: followLinks);
  @override
  Future<Directory> rename(String newPath) => _inner.rename(newPath);
  @override
  String resolveSymbolicLinksSync() => _inner.resolveSymbolicLinksSync();
  @override
  Future<String> resolveSymbolicLinks() => _inner.resolveSymbolicLinks();
  @override
  FileStat statSync() => _inner.statSync();
  @override
  Future<FileStat> stat() => _inner.stat();
  @override
  Stream<FileSystemEvent> watch(
          {int events = FileSystemEvent.all, bool recursive = false}) =>
      _inner.watch(events: events, recursive: recursive);
}

class _LocalJm extends JmNetwork {
  _LocalJm(this.baseUrl) : super.create();

  @override
  final String baseUrl;
}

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

  Uri _rewrite(Uri url) => url.host == 'picaapi.picacomic.com'
      ? url.replace(scheme: 'http', host: '127.0.0.1', port: port)
      : url;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, _rewrite(url));

  @override
  Future<HttpClientRequest> getUrl(Uri url) => _inner.getUrl(_rewrite(url));

  @override
  Future<HttpClientRequest> postUrl(Uri url) => _inner.postUrl(_rewrite(url));

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  Duration get idleTimeout => _inner.idleTimeout;
  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;

  @override
  set badCertificateCallback(
          bool Function(X509Certificate cert, String host, int port)? callback) =>
      _inner.badCertificateCallback = callback;

  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;

  @override
  bool get autoUncompress => _inner.autoUncompress;
  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;

  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory root;
  late SingleInstanceCookieJar jar;
  final originalJm = jmNetwork;
  HttpOverrides? prevHttp;

  String makeScript(String origin, {String key = 'retry_src'}) => '''
class RetrySrc extends ComicSource {
  name = "RetrySrc";
  key = "$key";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  url = "https://example.invalid/$key.js";
  account = {
    login: async (account, pwd) => {
      let res = await Network.post("$origin/login", {
        "Content-Type": "application/json"
      }, JSON.stringify({ account, pwd }));
      if (res.status !== 200) throw "login failed";
      let body = JSON.parse(res.body);
      await this.saveData("token", body.token);
      return "ok";
    },
    logout: () => {
      this.deleteData("token");
    },
  };
  comic = {
    sendComment: async (comicId, subId, content, replyTo) => {
      let token = this.loadData("token") || "";
      let res = await Network.post("$origin/comment", {
        "Content-Type": "application/json",
        "X-Token": token
      }, JSON.stringify({ comicId, content }));
      if (res.status === 401) throw "Login expired";
      if (res.status !== 200) throw "comment failed";
      return "ok";
    },
  };
  favorites = {
    multiFolder: false,
    addOrDelFavorite: async (comicId, folderId, isAdding) => {
      let token = this.loadData("token") || "";
      let res = await Network.post("$origin/fav", {
        "Content-Type": "application/json",
        "X-Token": token
      }, JSON.stringify({ comicId, isAdding }));
      if (res.status === 401) throw "Login expired";
      if (res.status !== 200) throw "fav failed";
      return "ok";
    },
    loadComics: async (page, folder) => {
      let token = this.loadData("token") || "";
      let res = await Network.get("$origin/fav_list?page=" + page, {
        "X-Token": token
      });
      if (res.status === 401) throw "Login expired";
      if (res.status !== 200) throw "list failed";
      let body = JSON.parse(res.body);
      return { comics: body.comics, maxPage: body.maxPage };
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
    for (final s in ComicSource.builtIn) {
      s.data = {};
    }
    ComicSource.sources = [];
    jar.deleteAll();
    PicacgNetwork.cache = null;
    JmNetwork.cache = null;
    jmNetwork = originalJm;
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
    appdata.settings[15] = '0';
    appdata.settings[37] = '0';
    appdata.settings[58] = '0';
    appdata.settings[88] = '0';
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
    PicacgNetwork.cache = null;
    JmNetwork.cache = null;
    jmNetwork = originalJm;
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
      // SQLite handle on Windows exit.
    }
  });

  group('1. Pre-restore operations never retry under restored account', () {
    for (final manual in [true, false]) {
      for (final op in ['unfavorite', 'favorite', 'loadComics', 'sendComment']) {
        test('custom $op stops after ${manual ? "manual" : "background"} restore swap',
            () async {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          final origin = 'http://127.0.0.1:${server.port}';
          final opStarted = Completer<void>();
          final opRelease = Completer<void>();
          final logins = <String>[];
          final opTokens = <String>[];

          server.listen((req) async {
            final body = await utf8.decoder.bind(req).join();
            final tok = req.headers.value('x-token') ?? '';
            if (req.uri.path == '/login') {
              final user = (jsonDecode(body) as Map)['account'] as String;
              logins.add(user);
              req.response.write(jsonEncode({'token': 'tok_${user}_fresh'}));
            } else {
              opTokens.add(tok);
              if (opTokens.length == 1) {
                if (!opStarted.isCompleted) opStarted.complete();
                await opRelease.future;
                req.response.statusCode = 401;
              } else {
                req.response.write(jsonEncode({
                  'comics': [
                    {
                      'id': 'a-comic',
                      'title': 'From A',
                      'cover': '$origin/c.png',
                    }
                  ],
                  'maxPage': 1,
                }));
              }
            }
            await req.response.close();
          });

          // Build backup A (version 5).
          File('${App.dataPath}/comic_source/retry_src.js')
              .writeAsStringSync(makeScript(origin));
          File('${App.dataPath}/comic_source/retry_src.data').writeAsStringSync(
              jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
          final backupA = '${root.path}/op_${op}_manual_$manual.picadata';
          await exportDataToFile(false, backupA, version: 5);

          // Switch local state to B (version 1).
          File('${App.dataPath}/comic_source/retry_src.data').writeAsStringSync(
              jsonEncode({'account': ['B', 'passB'], 'token': 'tok_B'}));
          appdata.settings[46] = '1';
          await ComicSource.reload();

          final sourceB = ComicSource.find('retry_src')!;
          late Future<Res<dynamic>> opFuture;
          if (op == 'unfavorite') {
            opFuture = sourceB.favoriteData!.addOrDelFavorite!('10', '', false);
          } else if (op == 'favorite') {
            opFuture = sourceB.favoriteData!.addOrDelFavorite!('10', '', true);
          } else if (op == 'loadComics') {
            opFuture = sourceB.favoriteData!.loadComic(1);
          } else {
            opFuture = sourceB.sendCommentFunc!('10', null, 'hello', null);
          }
          await opStarted.future;

          // Restore A; release the 401 Login expired right as comic_source is swapped.
          await IOOverrides.runWithIOOverrides(
            () => importBackup(backupA, manual: manual),
            _OnSourceSwapOverrides(() {
              if (!opRelease.isCompleted) opRelease.complete();
            }),
          );

          final res = await opFuture.timeout(const Duration(seconds: 5));
          expect(res.error, isTrue,
              reason: '$op must fail after account switch, not succeed as A');
          expect(res.errorMessage, contains('账号已切换'));
          expect(logins, isEmpty,
              reason: 'Must not trigger re-login for A from B operation');
          expect(opTokens, ['tok_B'],
              reason: 'Must not resend $op with A session: $opTokens');
        });
      }
    }

    test('background sync waiting on B relogin stops B unfavorite from resending as A',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final loginStarted = Completer<void>();
      final loginRelease = Completer<void>();
      final favTokens = <String>[];
      final logins = <String>[];

      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        if (req.uri.path == '/fav') {
          favTokens.add(req.headers.value('x-token') ?? '');
          if (favTokens.length == 1) {
            req.response.statusCode = 401;
          } else {
            req.response.write('{"ok":true}');
          }
        } else if (req.uri.path == '/login') {
          final user = (jsonDecode(body) as Map)['account'] as String;
          logins.add(user);
          if (!loginStarted.isCompleted) loginStarted.complete();
          await loginRelease.future;
          req.response.write(jsonEncode({'token': 'tok_${user}_new'}));
        }
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/retry_src.js')
          .writeAsStringSync(makeScript(origin));
      File('${App.dataPath}/comic_source/retry_src.data').writeAsStringSync(
          jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
      final backupA = '${root.path}/bg_wait_a.picadata';
      await exportDataToFile(false, backupA, version: 5);

      File('${App.dataPath}/comic_source/retry_src.data').writeAsStringSync(
          jsonEncode({'account': ['B', 'passB'], 'token': 'tok_B'}));
      appdata.settings[46] = '1';
      await ComicSource.reload();

      final opFuture = ComicSource.find('retry_src')!
          .favoriteData!
          .addOrDelFavorite!('10', '', false);
      await loginStarted.future;

      // Background sync waits for B's login, then switches disk to A.
      final syncFuture = importBackup(backupA);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      loginRelease.complete();

      await syncFuture.timeout(const Duration(seconds: 5));
      final res = await opFuture.timeout(const Duration(seconds: 5));
      expect(res.error, isTrue);
      expect(res.errorMessage, contains('账号已切换'));
      expect(logins, ['B']);
      expect(favTokens, ['tok_B'],
          reason: 'B unfavorite must not resend after sync switched to A: $favTokens');
      expect(ComicSource.find('retry_src')!.data['account'], ['A', 'passA']);
    });

    test('JM post stops after restore switches account instead of resending as A',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final started = Completer<void>();
      final release = Completer<void>();
      final paths = <String>[];

      server.listen((req) async {
        await req.drain<void>();
        paths.add(req.uri.path);
        if (req.uri.path == '/favorite' && paths.length == 1) {
          if (!started.isCompleted) started.complete();
          await release.future;
          req.response
            ..statusCode = 401
            ..write(jsonEncode({'errorMsg': '請先登入會員'}));
        } else {
          req.response.statusCode = 500;
        }
        await req.response.close();
      });

      appdata.settings[82] = '111111';
      final client = _LocalJm(origin);
      JmNetwork.cache = client;
      jmNetwork = client;

      jm.data = {'account': ['jmA', 'passA'], 'name': 'jmA', 'id': 1};
      await jm.saveData();
      final backupA = '${root.path}/jm_swap_a.picadata';
      await exportDataToFile(false, backupA, version: 5);

      jm.data = {'account': ['jmB', 'passB'], 'name': 'jmB', 'id': 2};
      await jm.saveData();
      appdata.settings[46] = '1';
      await ComicSource.reload();

      final opFuture = client.favorite('55', null);
      await started.future;

      await IOOverrides.runWithIOOverrides(
        () => importBackup(backupA, manual: true),
        _OnSourceSwapOverrides(() {
          if (!release.isCompleted) release.complete();
        }),
      );

      final res = await opFuture.timeout(const Duration(seconds: 5));
      expect(res.error, isTrue);
      expect(res.errorMessage, contains('账号已切换'));
      expect(paths, ['/favorite'],
          reason: 'JM must not relogin or resend /favorite as A: $paths');
    });

    test('custom unfavorite 401 arriving right after restore completes must not relogin or resend as A',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final started = Completer<void>();
      final release = Completer<void>();
      final logins = <String>[];
      final favTokens = <String>[];

      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        if (req.uri.path == '/login') {
          final user = (jsonDecode(body) as Map)['account'] as String;
          logins.add(user);
          req.response.write(jsonEncode({'token': 'tok_${user}_fresh'}));
        } else {
          favTokens.add(req.headers.value('x-token') ?? '');
          if (favTokens.length == 1) {
            if (!started.isCompleted) started.complete();
            await release.future;
            req.response.statusCode = 401;
          } else {
            req.response.write('{"ok":true}');
          }
        }
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/retry_src.js')
          .writeAsStringSync(makeScript(origin));
      File('${App.dataPath}/comic_source/retry_src.data').writeAsStringSync(
          jsonEncode({'account': ['A', 'passA'], 'token': 'tok_A'}));
      final backupA = '${root.path}/after_restore_a.picadata';
      await exportDataToFile(false, backupA, version: 5);

      File('${App.dataPath}/comic_source/retry_src.data').writeAsStringSync(
          jsonEncode({'account': ['B', 'passB'], 'token': 'tok_B'}));
      appdata.settings[46] = '1';
      await ComicSource.reload();

      final opFuture = ComicSource.find('retry_src')!
          .favoriteData!
          .addOrDelFavorite!('10', '', false);
      await started.future;

      await importBackup(backupA, manual: true);
      release.complete();

      final res = await opFuture.timeout(const Duration(seconds: 5));
      expect(res.error, isTrue);
      expect(res.errorMessage, contains('账号已切换'));
      expect(logins, isEmpty);
      expect(favTokens, ['tok_B']);
    });

    test('PicACG post stops after restore switches account instead of resending as A',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final started = Completer<void>();
      final release = Completer<void>();
      final paths = <String>[];

      server.listen((req) async {
        await req.drain<void>();
        paths.add(req.uri.path);
        if (req.uri.path.endsWith('/favourite') && paths.length == 1) {
          if (!started.isCompleted) started.complete();
          await release.future;
          req.response
            ..statusCode = 401
            ..write(jsonEncode({'message': 'unauthorized'}));
        } else if (req.uri.path.endsWith('/sign-in')) {
          req.response.write(jsonEncode({
            'message': 'success',
            'data': {'token': 'tok_pica_new'}
          }));
        } else {
          req.response.write(jsonEncode({'message': 'success', 'data': {}}));
        }
        await req.response.close();
      });

      appdata.settings[82] = '111111';
      picacg.data = {'account': ['picaA', 'passA'], 'token': 'tok_A'};
      await picacg.saveData();
      final backupA = '${root.path}/pica_swap_a.picadata';
      await exportDataToFile(false, backupA, version: 5);

      picacg.data = {'account': ['picaB', 'passB'], 'token': 'tok_B'};
      await picacg.saveData();
      appdata.settings[46] = '1';
      await ComicSource.reload();
      PicacgNetwork.syncSession();

      await HttpOverrides.runWithHttpOverrides(() async {
        final opFuture = network.post(
          'https://picaapi.picacomic.com/comics/123/favourite',
          null,
        );
        await started.future;

        await IOOverrides.runWithIOOverrides(
          () => importBackup(backupA, manual: true),
          _OnSourceSwapOverrides(() {
            if (!release.isCompleted) release.complete();
          }),
        );

        final res = await opFuture.timeout(const Duration(seconds: 5));
        expect(res.error, isTrue);
        expect(res.errorMessage, contains('账号已切换'));
        expect(paths, ['/comics/123/favourite'],
            reason: 'PicACG must not relogin or resend /favourite as A: $paths');
      }, _RedirectHttpOverrides(server.port));
    });
  });

  group('2. Concurrent and sequential favorite page expirations share one relogin when idle',
      () {
    test('two favorite pages expiring sequentially share one relogin and both succeed',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final loginStarted = Completer<void>();
      final loginRelease = Completer<void>();
      final page2Expired = Completer<void>();
      var loginCalls = 0;

      server.listen((req) async {
        await req.drain<void>();
        final tok = req.headers.value('x-token') ?? '';
        if (req.uri.path == '/login') {
          loginCalls++;
          if (!loginStarted.isCompleted) loginStarted.complete();
          await loginRelease.future;
          req.response.write(jsonEncode({'token': 'tok_fresh'}));
        } else if (req.uri.path == '/fav_list') {
          final page = req.uri.queryParameters['page'];
          if (tok != 'tok_fresh') {
            req.response.statusCode = 401;
            if (page == '2' && !page2Expired.isCompleted) {
              page2Expired.complete();
            }
          } else {
            req.response.write(jsonEncode({
              'comics': [
                {'id': 'p$page', 'title': 'Page $page', 'cover': '$origin/$page.png'}
              ],
              'maxPage': 2,
            }));
          }
        }
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/retry_src.js')
          .writeAsStringSync(makeScript(origin));
      File('${App.dataPath}/comic_source/retry_src.data').writeAsStringSync(
          jsonEncode({'account': ['U', 'P'], 'token': 'tok_expired'}));
      await ComicSource.reload();

      final fav = ComicSource.find('retry_src')!.favoriteData!;
      // Page 1 expires first and starts relogin.
      final p1 = fav.loadComic(1);
      await loginStarted.future;

      // Page 2 expires afterwards while page 1's relogin is still in-flight.
      final p2 = fav.loadComic(2);
      await page2Expired.future;
      await Future<void>.delayed(const Duration(milliseconds: 50));

      loginRelease.complete();
      final results = await Future.wait([p1, p2]).timeout(const Duration(seconds: 5));

      expect(loginCalls, 1, reason: 'Expected shared single relogin, got $loginCalls');
      expect(results[0].error, isFalse, reason: results[0].errorMessage);
      expect(results[1].error, isFalse, reason: results[1].errorMessage);
      expect(results[0].data.single.id, 'p1');
      expect(results[1].data.single.id, 'p2');
    });

    test('two favorite pages expiring simultaneously share one relogin and both succeed',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final bothArrived = Completer<void>();
      final release401 = Completer<void>();
      var expiredCount = 0;
      var loginCalls = 0;

      server.listen((req) async {
        await req.drain<void>();
        final tok = req.headers.value('x-token') ?? '';
        if (req.uri.path == '/login') {
          loginCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          req.response.write(jsonEncode({'token': 'tok_fresh'}));
        } else if (req.uri.path == '/fav_list') {
          final page = req.uri.queryParameters['page'];
          if (tok != 'tok_fresh') {
            expiredCount++;
            if (expiredCount == 2 && !bothArrived.isCompleted) {
              bothArrived.complete();
            }
            await release401.future;
            req.response.statusCode = 401;
          } else {
            req.response.write(jsonEncode({
              'comics': [
                {'id': 'p$page', 'title': 'Page $page', 'cover': '$origin/$page.png'}
              ],
              'maxPage': 2,
            }));
          }
        }
        await req.response.close();
      });

      File('${App.dataPath}/comic_source/retry_src.js')
          .writeAsStringSync(makeScript(origin));
      File('${App.dataPath}/comic_source/retry_src.data').writeAsStringSync(
          jsonEncode({'account': ['U', 'P'], 'token': 'tok_expired'}));
      await ComicSource.reload();

      final fav = ComicSource.find('retry_src')!.favoriteData!;
      final p1 = fav.loadComic(1);
      final p2 = fav.loadComic(2);
      await bothArrived.future;
      release401.complete();

      final results = await Future.wait([p1, p2]).timeout(const Duration(seconds: 5));
      expect(loginCalls, 1, reason: 'Expected shared single relogin, got $loginCalls');
      expect(results[0].error, isFalse, reason: results[0].errorMessage);
      expect(results[1].error, isFalse, reason: results[1].errorMessage);
      expect(results[0].data.single.id, 'p1');
      expect(results[1].data.single.id, 'p2');
    });
  });

  test('3. Login expired arriving while ComicSource.sources is cleared returns Res.error without throwing',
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
      req.response.statusCode = 401;
      await req.response.close();
    });

    File('${App.dataPath}/comic_source/retry_src.js')
        .writeAsStringSync(makeScript(origin));
    File('${App.dataPath}/comic_source/retry_src.data').writeAsStringSync(
        jsonEncode({'account': ['U', 'P'], 'token': 'tok_1'}));
    await ComicSource.reload();

    final source = ComicSource.find('retry_src')!;
    final favFuture = source.favoriteData!.addOrDelFavorite!('1', '', false);
    await started.future;

    // Simulate reload having cleared ComicSource.sources before re-registering.
    ComicSource.sources.clear();
    release.complete();

    final res = await favFuture.timeout(const Duration(seconds: 5));
    expect(res.error, isTrue);

    // Calling again when source is already absent must also return Res.error, not throw.
    final absentFav = await source.favoriteData!.loadComic(1);
    expect(absentFav.error, isTrue);
    final absentComment = await source.sendCommentFunc!('1', null, 'hi', null);
    expect(absentComment.error, isTrue);
  });
}
