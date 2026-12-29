@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/built_in/ht_manga.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/nhentai_network/login.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/accounts_page.dart';
import 'package:pica_comic/pages/ehentai/eh_login_page.dart';
import 'package:pica_comic/pages/main_page.dart';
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

/// Pauses [importBackup] inside the exclusive swap window during
/// [ComicSource.reload] (`await Directory('.../comic_source').exists()`).
/// When [failAfterRelease] is true, fails the `/settings` write first so
/// the pause happens inside the rollback swap window.
final class _PauseInSwapOverrides extends IOOverrides {
  _PauseInSwapOverrides({this.failAfterRelease = false});

  final bool failAfterRelease;
  final entered = Completer<void>();
  final release = Completer<void>();
  bool _triggered = false;
  bool _failed = false;

  @override
  File createFile(String path) {
    final raw = super.createFile(path);
    if (!failAfterRelease) return raw;
    return _FailSettingsFile(raw, (p) {
      if (!_failed && SessionGate.isSwapping &&
          p.replaceAll('\\', '/').endsWith('/settings')) {
        _failed = true;
        throw const FileSystemException('Simulated swap failure');
      }
    });
  }

  @override
  Directory createDirectory(String path) => _PauseDir(
        super.createDirectory(path),
        onExists: (p) async {
          if (!_triggered &&
              SessionGate.isSwapping &&
              p.replaceAll('\\', '/').endsWith('/comic_source')) {
            _triggered = true;
            if (!entered.isCompleted) entered.complete();
            await release.future;
          }
        },
      );
}

class _PauseDir implements Directory {
  _PauseDir(this._inner, {required this.onExists});
  final Directory _inner;
  final Future<void> Function(String path) onExists;

  @override
  Future<bool> exists() async {
    await onExists(_inner.path);
    return _inner.exists();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      Function.apply(_inner.noSuchMethod, [invocation]);

  @override
  String get path => _inner.path;
  @override
  Uri get uri => _inner.uri;
  @override
  Directory get absolute => _inner.absolute;
  @override
  Directory get parent => _inner.parent;
  @override
  bool get isAbsolute => _inner.isAbsolute;
  @override
  bool existsSync() => _inner.existsSync();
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
  Directory renameSync(String newPath) => _inner.renameSync(newPath);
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
    test('Must-Fix 1A: Custom relogin during swap window fails immediately and never overwrites restored account',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final targetLogins = <String>[];

      server.listen((req) async {
        final raw = await utf8.decoder.bind(req).join();
        final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
        if (req.uri.path == '/login/s_target') {
          targetLogins.add(body['account'] as String);
          req.response.write(jsonEncode({'token': 'tok_${body['account']}'}));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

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

      final target = ComicSource.find('s_target')!;
      final pause = _PauseInSwapOverrides();
      addTearDown(() {
        if (!pause.release.isCompleted) pause.release.complete();
      });
      final restoreFuture = IOOverrides.runWithIOOverrides(
        () => importBackup(backupA, manual: true),
        pause,
      );
      await pause.entered.future;

      // Trigger relogin (same call as AccountsPage "重新登录") during swap window.
      final reloginRes = await target
          .login('userB', 'passB')
          .timeout(const Duration(seconds: 2));
      expect(reloginRes.error, isTrue);
      expect(reloginRes.errorMessage, '正在恢复数据，请稍后再试');

      pause.release.complete();
      await restoreFuture;

      expect(targetLogins, isEmpty);
      expect(ComicSource.find('s_target')!.data['account'], ['userA', 'passA']);
      final disk = jsonDecode(
          File('${App.dataPath}/comic_source/s_target.data').readAsStringSync());
      expect(disk['account'], ['userA', 'passA']);
    });

    testWidgets(
        'Must-Fix 1B: Closing custom login page while restore swap runs never replays login after restore',
        (tester) async {
      HttpServer? server;
      try {
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final origin = 'http://127.0.0.1:${server!.port}';
          final targetLogins = <String>[];

          server!.listen((req) async {
            final raw = await utf8.decoder.bind(req).join();
            final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
            if (req.uri.path == '/login/s_target') {
              targetLogins.add(body['account'] as String);
              req.response.write(jsonEncode({'token': 'tok_${body['account']}'}));
            } else {
              req.response.statusCode = 404;
            }
            await req.response.close();
          });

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

          // Open login page before restore starts, then enter swap window before submitting.
          await tester.pumpWidget(MaterialApp(
              navigatorKey: App.navigatorKey,
              builder: (_, child) => OverlayWidget(child!),
              home: const AccountsPage()));
          await tester.pump();
          await tester.tap(find.text('登录').last);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          final pause = _PauseInSwapOverrides();
          addTearDown(() {
            if (!pause.release.isCompleted) pause.release.complete();
          });
          final restoreFuture = IOOverrides.runWithIOOverrides(
            () => importBackup(backupA, manual: true),
            pause,
          );
          await pause.entered.future;

          await tester.enterText(find.byType(TextField).at(0), 'userB');
          await tester.enterText(find.byType(TextField).at(1), 'passB');
          await tester.tap(find.text('继续'));
          await tester.pump();

          final nav = tester.state<NavigatorState>(find.byType(Navigator));
          nav.pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          pause.release.complete();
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

    test('Must-Fix 5: Built-in PicACG/JM/HT login and updateProfile during swap window fail immediately',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var picaCalls = 0;

      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/auth/sign-in' || req.uri.path == '/users/profile') {
          picaCalls++;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      await HttpOverrides.runZoned(() async {
        appdata.settings[82] = '111111';
        appdata.settings[46] = '10';
        await appdata.writeData(false);
        File('${App.dataPath}/comic_source/picacg.data')
            .writeAsStringSync(jsonEncode({'account': null}));
        final backupLoggedOut = '${root.path}/mf5.picadata';
        await exportDataToFile(false, backupLoggedOut);

        File('${App.dataPath}/comic_source/picacg.data').writeAsStringSync(
            jsonEncode({'account': ['old', 'p'], 'token': 'tok_old'}));
        await ComicSource.reload();

        final pause = _PauseInSwapOverrides();
        addTearDown(() {
          if (!pause.release.isCompleted) pause.release.complete();
        });
        final restoreFuture = IOOverrides.runWithIOOverrides(
          () => importBackup(backupLoggedOut, manual: true),
          pause,
        );
        await pause.entered.future;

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

        pause.release.complete();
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

    test('Suggestion 2: keepSettings source merge completes immediately without bumping epoch or disturbing active login',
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

      final epochBefore = SessionGate.epoch;
      final activeBefore = ComicSource.find('s_active')!;
      final loginFuture = activeBefore.login('alice', 'secret');
      await loginStarted.future;

      // keepSettings missing-source merge completes immediately without waiting
      // on s_active's login, without bumping epoch, and without replacing s_active.
      await importBackup(backupExtra, keepSettings: true)
          .timeout(const Duration(seconds: 5));
      expect(SessionGate.epoch, epochBefore);
      expect(identical(ComicSource.find('s_active'), activeBefore), isTrue);
      expect(ComicSource.find('s_extra'), isNotNull);

      releaseLogin.complete();
      final loginRes = await loginFuture.timeout(const Duration(seconds: 5));

      expect(loginRes.success, isTrue, reason: loginRes.errorMessage);
      expect(ComicSource.find('s_active')!.isLogin, isTrue);
      expect(ComicSource.find('s_active')!.data['token'], 'tok_ok');
    });

    testWidgets(
        'Suggestion 3: Built-in source toggle is blocked during swap window without corrupting settings or locking switch',
        (tester) async {
      await tester.runAsync(() async {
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

        final pause = _PauseInSwapOverrides();
        addTearDown(() {
          if (!pause.release.isCompleted) pause.release.complete();
        });
        final restoreFuture = IOOverrides.runWithIOOverrides(
          () => importBackup(backup, manual: true),
          pause,
        );
        await pause.entered.future;

        // Tap first built-in switch (picacg) during swap -> must be rejected!
        await tester.tap(find.byType(Switch).first);
        await tester.pump();
        expect(appdata.appSettings.isComicSourceEnabled('picacg'), isTrue);
        expect(ComicSource.find('picacg'), isNotNull);

        pause.release.complete();
        await restoreFuture;
        await tester.pump();

        // Switch must still work after restore completes (not stuck in isLoading).
        await tester.tap(find.byType(Switch).first);
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(appdata.appSettings.isComicSourceEnabled('picacg'), isFalse);
        expect(ComicSource.find('picacg'), isNull);
      });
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
        final sMain = ComicSource.find('s_main')!;
        final busyFuture = ComicSource.find('s_busy')!.login('u', 'p');
        final epFuture = sMain.loadComicPages!('c1', 'e1');
        await busyStarted.future;
        await epStarted.future;

        // Start restore according to mode and pause inside the short swap window.
        final pause = _PauseInSwapOverrides(failAfterRelease: mode == 'rollback');
        addTearDown(() {
          if (!pause.release.isCompleted) pause.release.complete();
        });
        FakeWebdav? dav;
        Future<void> restoreFuture;
        if (mode == 'manual') {
          restoreFuture = IOOverrides.runWithIOOverrides(
            () => importBackup(backupA, manual: true).then((_) {}),
            pause,
          );
        } else if (mode == 'background') {
          resetSync();
          dav = FakeWebdav();
          await dav.start();
          addTearDown(dav.stop);
          dav.files['/20.picadata'] = File(backupA).readAsBytesSync();
          appdata.settings[45] = dav.config;
          restoreFuture = IOOverrides.runWithIOOverrides(
            () => Webdav.downloadData().then((ok) {
              expect(ok, isTrue);
            }),
            pause,
          );
        } else {
          restoreFuture = IOOverrides.runWithIOOverrides(
            () => importBackup(backupA, manual: true).then(
              (_) => fail('Expected rollback failure'),
              onError: (_) {},
            ),
            pause,
          );
        }

        // Wait until restore enters the exclusive swap window (never waits on s_busy).
        await pause.entered.future;

        // Fire new operations during swap window: login, relogin, fav (401), comment (401).
        final newLogin = await sMain
            .login('acctC', 'passC')
            .timeout(const Duration(seconds: 2));
        expect(newLogin.error, isTrue);
        expect(newLogin.errorMessage, '正在恢复数据，请稍后再试');

        final newRelogin = await sMain
            .reLogin()
            .timeout(const Duration(seconds: 2));
        expect(newRelogin, isFalse);

        final favRes = await sMain
            .favoriteData!
            .addOrDelFavorite!('1', '', true)
            .timeout(const Duration(seconds: 2));
        expect(favRes.error, isTrue);

        final commentRes = await sMain
            .sendCommentFunc!('1', null, 'hi', null)
            .timeout(const Duration(seconds: 2));
        expect(commentRes.error, isTrue);

        // Release swap window -> restore finishes/rolls back even while s_busy is still hung.
        pause.release.complete();
        await restoreFuture.timeout(const Duration(seconds: 10));

        // Now release pre-restore s_busy login -> must return restoredRetryMessage!
        releaseBusy.complete();
        final lateBusy = await busyFuture.timeout(const Duration(seconds: 5));
        expect(lateBusy.error, isTrue);
        expect(lateBusy.errorMessage, SessionGate.restoredRetryMessage);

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
        expect(favTokens, isEmpty);
        expect(commentTokens, isEmpty);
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

          // Start in-flight PicACG login + in-flight EH favorites fetch.
          final picaPending = picacg.reLogin();
          final ehFavFuture = EhNetwork().getGalleries(
              'https://e-hentai.org/favorites.php',
              favoritePage: true);
          await picaLoginStarted.future;
          await ehFavStarted.future;

          final pause = _PauseInSwapOverrides(failAfterRelease: mode == 'rollback');
          addTearDown(() {
            if (!pause.release.isCompleted) pause.release.complete();
          });
          FakeWebdav? dav;
          Future<void> restoreFuture;
          if (mode == 'manual') {
            restoreFuture = IOOverrides.runWithIOOverrides(
              () => importBackup(backupA, manual: true).then((_) {}),
              pause,
            );
          } else if (mode == 'background') {
            resetSync();
            dav = FakeWebdav();
            await dav.start();
            addTearDown(dav.stop);
            dav.files['/20.picadata'] = File(backupA).readAsBytesSync();
            appdata.settings[45] = dav.config;
            restoreFuture = IOOverrides.runWithIOOverrides(
              () => Webdav.downloadData().then((ok) {
                expect(ok, isTrue);
              }),
              pause,
            );
          } else {
            restoreFuture = IOOverrides.runWithIOOverrides(
              () => importBackup(backupA, manual: true).then(
                (_) => fail('Expected rollback failure'),
                onError: (_) {},
              ),
              pause,
            );
          }

          await pause.entered.future;

          // Concurrent new built-in operations during swap window must all reject immediately.
          expect((await jm.login('x', 'y')).errorMessage,
              SessionGate.restoringMessage);
          expect((await htManga.login('x', 'y')).errorMessage,
              SessionGate.restoringMessage);
          expect((await PicacgNetwork().updateProfile()).errorMessage,
              SessionGate.restoringMessage);
          expect(SessionGate.tryRunSync(() {}), isFalse);

          // Release swap window -> restore completes/rolls back without waiting on PicACG login.
          pause.release.complete();
          await restoreFuture.timeout(const Duration(seconds: 10));

          // Now release pre-restore PicACG relogin -> must return false & leave restored session intact.
          picaLoginRelease.complete();
          expect(await picaPending.timeout(const Duration(seconds: 5)), isFalse);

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
          expect(SessionGate.isSwapping, isFalse);
        }, createHttpClient: (ctx) => _RedirectHttpOverrides(server.port).createHttpClient(ctx));
      });
    }
  });

  group('Pre-audit 2 (4 must-fix + suggestion 3)', () {
    test('Pre2 Must-Fix 1: Interleaved old/new JS requests with intervening runCode isolate cookies and data by instanceId',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final oldStarted = Completer<void>();
      final oldRelease = Completer<void>();
      final newStarted = Completer<void>();
      final newRelease = Completer<void>();
      var epCount = 0;

      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/ep/s_iso') {
          final n = ++epCount;
          if (n == 1) {
            if (!oldStarted.isCompleted) oldStarted.complete();
            await oldRelease.future;
            req.response
              ..cookies.add(Cookie('http_sid', 'stale_old_http')..path = '/')
              ..write(jsonEncode({
                'cookie': 'stale_old_js',
                'tag': 'old_tag',
                'images': ['$origin/old.png'],
              }));
          } else if (n == 2) {
            if (!newStarted.isCompleted) newStarted.complete();
            await newRelease.future;
            req.response
              ..cookies.add(Cookie('http_sid', 'fresh_new_http')..path = '/')
              ..write(jsonEncode({
                'cookie': 'fresh_new_js',
                'tag': 'new_tag',
                'images': ['$origin/new.png'],
              }));
          } else {
            // Second HTTP call triggered by old JS instance after restore.
            req.response
              ..cookies.add(Cookie('http_sid', 'stale_second_http')..path = '/')
              ..write(jsonEncode({'ok': true}));
          }
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final script = '''
class SIso extends ComicSource {
  name = "s_iso";
  key = "s_iso";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  url = "https://example.invalid/s_iso.js";
  comic = {
    loadEp: async (comicId, epId) => {
      let res = await Network.get("$origin/ep/s_iso");
      let body = JSON.parse(res.body);
      await this.saveData("lastEp", body.tag);
      Network.setCookies("$origin", [Cookie("js_sid", body.cookie)]);
      if (body.tag === "old_tag") {
        await Network.get("$origin/ep/s_iso");
      }
      return { images: body.images };
    },
  };
}
''';

      File('${App.dataPath}/comic_source/s_iso.js').writeAsStringSync(script);
      File('${App.dataPath}/comic_source/s_iso.data')
          .writeAsStringSync(jsonEncode({'lastEp': 'restored_A'}));
      jar.saveFromResponse(Uri.parse(origin), [
        Cookie('http_sid', 'restored_A_http'),
        Cookie('js_sid', 'restored_A_js'),
      ]);
      appdata.settings[46] = '10';
      await appdata.writeData(false);
      final backupA = '${root.path}/pre2_mf1.picadata';
      await exportDataToFile(false, backupA);

      await ComicSource.reload();

      // Start R_old before restore.
      final oldFuture = ComicSource.find('s_iso')!.loadComicPages!('1', '1');
      await oldStarted.future;

      // Restore backup A -> new instanceId created for s_iso.
      await importBackup(backupA, manual: true);

      // Start R_new on the new instance, AND run an unrelated JsEngine.runCode
      // in between (previously _needsEpochReset wiped _lastHttpEpoch!).
      final newFuture = ComicSource.find('s_iso')!.loadComicPages!('1', '2');
      await newStarted.future;
      expect(JsEngine().runCode('1 + 1'), 2);

      // Release R_new first, then R_old (which also fires a second Network.get
      // carrying Set-Cookie + Network.setCookies + saveData).
      newRelease.complete();
      final newRes = await newFuture.timeout(const Duration(seconds: 5));
      expect(newRes.error, isFalse, reason: newRes.errorMessage);
      expect(newRes.data, ['$origin/new.png']);

      oldRelease.complete();
      final oldRes = await oldFuture.timeout(const Duration(seconds: 5));
      expect(oldRes.error, isFalse, reason: oldRes.errorMessage);
      expect(oldRes.data, ['$origin/old.png']);

      // Cookies & data must reflect R_new, never R_old or R_old's 2nd request!
      final cookies = jar.loadForRequestCookieHeader(Uri.parse(origin));
      expect(cookies, contains('http_sid=fresh_new_http'));
      expect(cookies, contains('js_sid=fresh_new_js'));
      expect(cookies, isNot(contains('stale_old')));
      expect(cookies, isNot(contains('stale_second')));

      expect(ComicSource.find('s_iso')!.data['lastEp'], 'new_tag');
      final disk = jsonDecode(
          File('${App.dataPath}/comic_source/s_iso.data').readAsStringSync());
      expect(disk['lastEp'], 'new_tag');
    });

    testWidgets(
        'Pre2 Must-Fix 2: DesktopWebview.open() throwing PlatformException reports failure cleanly and never breaks restore or login',
        (tester) async {
      const channel = MethodChannel('webview_window');
      const clientChannel = MethodChannel('webview_message/client_channel');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'isWebviewAvailable') return true;
        if (call.method == 'create') {
          throw PlatformException(code: 'WEBVIEW_INIT', message: 'WebView2 missing');
        }
        return null;
      });
      messenger.setMockMethodCallHandler(clientChannel, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(clientChannel, null);
      });

      await tester.runAsync(() async {
        appdata.settings[82] = '111111';
        await ComicSource.reload();

        await tester.pumpWidget(MaterialApp(
            navigatorKey: App.navigatorKey,
            builder: (_, child) => OverlayWidget(child!),
            home: const EhLoginPage()));
        await tester.pump();

        // 1. EH desktop webview open() throws -> handled cleanly with toast.
        await tester.tap(find.text('在Webview中登录'));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
        expect(find.text('登录失败'), findsOneWidget);
        expect(SessionGate.isSwapping, isFalse);

        // 2. NH desktop webview open() throws -> onFinished still fires cleanly.
        final nhDone = Completer<void>();
        nhLogin(() {
          if (!nhDone.isCompleted) nhDone.complete();
        });
        await nhDone.future.timeout(const Duration(seconds: 2));
        expect(NhentaiNetwork().logged, isFalse);

        // 3. Subsequent backup restore succeeds immediately without blocking.
        final backup = '${root.path}/pre2_mf2.picadata';
        await exportDataToFile(false, backup);
        await importBackup(backup, manual: true)
            .timeout(const Duration(seconds: 5));
        expect(SessionGate.isSwapping, isFalse);
      });
    });

    testWidgets(
        'Pre2 Must-Fix 3: NH desktop webview login during keepSettings sync succeeds and during session restore invalidates cleanly',
        (tester) async {
      const channel = MethodChannel('webview_window');
      const clientChannel = MethodChannel('webview_message/client_channel');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var nextViewId = 100;
      final closedIds = <int>[];
      final openIds = <int>[];

      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'isWebviewAvailable':
            return true;
          case 'create':
            final id = ++nextViewId;
            openIds.add(id);
            return id;
          case 'launch':
          case 'addScriptToExecuteOnDocumentCreated':
            return null;
          case 'close':
            final id = (call.arguments as Map)['viewId'] as int;
            closedIds.add(id);
            return null;
          case 'getAllCookies':
            return [
              {
                'name': 'sessionid',
                'value': 'nh_webview_tok',
                'domain': '.nhentai.net',
                'path': '/',
                'secure': true,
                'httpOnly': true,
                'sessionOnly': true,
              }
            ];
          default:
            return null;
        }
      });
      messenger.setMockMethodCallHandler(clientChannel, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(clientChannel, null);
      });

      Future<void> emitWebMessage(int viewId, String title) async {
        final payload = jsonEncode({
          'id': 'document_created',
          'data': {'title': title, 'url': 'https://nhentai.net/', 'ua': 'TestUA'},
        });
        await messenger.handlePlatformMessage(
          'webview_window',
          const StandardMethodCodec().encodeMethodCall(MethodCall(
            'onWebMessageReceived',
            {'id': viewId, 'message': payload},
          )),
          (_) {},
        );
      }

      await tester.runAsync(() async {
        appdata.settings[82] = '111111';
        appdata.settings[46] = '5';
        await appdata.writeData(false);
        await ComicSource.reload();

        await tester.pumpWidget(MaterialApp(
            navigatorKey: App.navigatorKey,
            builder: (_, child) => OverlayWidget(child!),
            home: const Scaffold(body: SizedBox())));
        await tester.pump();

        // Build a backup with logged-out NH (version 20) for session-changing sync,
        // and a keepSettings backup (version 5).
        final backupOut = '${root.path}/pre2_mf3_out.picadata';
        nhentai.data = {'account': null};
        await nhentai.saveData();
        await exportDataToFile(false, backupOut, version: 20);

        // Scenario A: keepSettings background sync during open NH webview login ->
        // sync does NOT block, and subsequent root-Zone webview submit succeeds!
        final nhDoneA = Completer<void>();
        nhLogin(() {
          if (!nhDoneA.isCompleted) nhDoneA.complete();
        });
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(openIds, hasLength(1));
        final viewA = openIds.last;

        await importBackup(backupOut, keepSettings: true)
            .timeout(const Duration(seconds: 5));
        await emitWebMessage(viewA, 'nhentai: home');
        await nhDoneA.future.timeout(const Duration(seconds: 2));
        expect(NhentaiNetwork().logged, isTrue);
        expect(
          jar.loadForRequestCookieHeader(Uri.parse('https://nhentai.net')),
          contains('sessionid=nh_webview_tok'),
        );
        expect(closedIds, contains(viewA));

        // Scenario B: session-changing background WebDAV sync during open NH webview
        // login -> sync completes immediately without waiting, and subsequent webview
        // submit is invalidated with restoredRetryMessage, closes window, no cookie write!
        NhentaiNetwork().logout();
        jar.deleteAll();
        appdata.settings[46] = '5';
        await appdata.writeData(false);
        resetSync();
        final dav = FakeWebdav();
        await dav.start();
        addTearDown(dav.stop);
        dav.files['/20.picadata'] = File(backupOut).readAsBytesSync();

        final nhDoneB = Completer<void>();
        nhLogin(() {
          if (!nhDoneB.isCompleted) nhDoneB.complete();
        });
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final viewB = openIds.last;

        expect(
          await Webdav.downloadData(dav.config).timeout(const Duration(seconds: 5)),
          isTrue,
        );
        await emitWebMessage(viewB, 'nhentai: home');
        await nhDoneB.future.timeout(const Duration(seconds: 2));
        await tester.pump();
        expect(NhentaiNetwork().logged, isFalse);
        expect(
          jar.loadForRequestCookieHeader(Uri.parse('https://nhentai.net')),
          isEmpty,
        );
        expect(closedIds, contains(viewB));
        expect(find.text(SessionGate.restoredRetryMessage), findsOneWidget);
      });
    });

    testWidgets(
        'Pre2 Must-Fix 4: Slow cold-start updateProfile and open webview never block other login, settings, 401 relogin, or sync',
        (tester) async {
      const channel = MethodChannel('webview_window');
      const clientChannel = MethodChannel('webview_message/client_channel');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'isWebviewAvailable') return true;
        if (call.method == 'create') return 201;
        return null;
      });
      messenger.setMockMethodCallHandler(clientChannel, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(clientChannel, null);
      });

      HttpServer? server;
      try {
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final origin = 'http://127.0.0.1:${server!.port}';
          final profileStarted = Completer<void>();
          final profileRelease = Completer<void>();
          var favCount = 0;

          server!.listen((req) async {
            await req.drain<void>();
            if (req.uri.path == '/users/profile') {
              if (!profileStarted.isCompleted) profileStarted.complete();
              await profileRelease.future;
              req.response.write(jsonEncode({
                'code': 200,
                'message': 'success',
                'data': {
                  'user': {
                    '_id': '1',
                    'email': 'stale@e.com',
                    'exp': 1,
                    'level': 1,
                    'name': 'StaleProfile',
                    'title': 'T',
                    'isPunched': false,
                    'slogan': '',
                    'character': ''
                  }
                }
              }));
            } else if (req.uri.path == '/users-check_login.html') {
              req.response
                ..cookies.add(Cookie('ht_sid', 'ht_ok'))
                ..write(jsonEncode({'html': '登錄成功'}));
            } else if (req.uri.path == '/favs/s_401') {
              favCount++;
              if (favCount == 1) {
                req.response.statusCode = 401;
              } else {
                req.response.write(jsonEncode({'comics': []}));
              }
            } else if (req.uri.path == '/login/s_401') {
              req.response.write(jsonEncode({'token': 'tok_refreshed'}));
            } else {
              req.response.statusCode = 404;
            }
            await req.response.close();
          });

          await HttpOverrides.runZoned(() async {
            appdata.settings[82] = '111111';
            appdata.settings[31] = origin;
            appdata.settings[46] = '20';
            await appdata.writeData(false);
            File('${App.dataPath}/comic_source/picacg.data').writeAsStringSync(
                jsonEncode({
              'account': ['picaA', 'passA'],
              'token': 'tok_A',
              'user': Profile('1', '', 'a@e.com', 1, 1, 'RestoredA', 'T', false, '', '').toJson(),
            }));
            File('${App.dataPath}/comic_source/s_401.js')
                .writeAsStringSync(_customScript(origin, 's_401', 'S401Pre2'));
            final backupA = '${root.path}/pre2_mf4_a.picadata';
            await exportDataToFile(false, backupA, version: 20);

            File('${App.dataPath}/comic_source/picacg.data').writeAsStringSync(
                jsonEncode({'account': ['picaB', 'passB'], 'token': 'tok_B'}));
            File('${App.dataPath}/comic_source/s_401.data').writeAsStringSync(
                jsonEncode({'account': ['u401', 'p401'], 'token': 'tok_old'}));
            appdata.settings[46] = '5';
            await appdata.writeData(false);
            await ComicSource.reload();

            // 1. Start hanging cold-start updateProfile() AND open NH desktop webview.
            final slowProfile = PicacgNetwork().updateProfile();
            await profileStarted.future;
            nhLogin(() {});
            await Future<void>.delayed(const Duration(milliseconds: 50));

            // 2. Unrelated login, settings mutation (tryRunSync), and 401 auto-relogin
            //    all succeed normally while slowProfile & webview are open!
            final htRes = await htManga
                .login('htUser', 'htPass')
                .timeout(const Duration(seconds: 5));
            expect(htRes.success, isTrue, reason: htRes.errorMessage);
            expect(SessionGate.tryRunSync(() {}), isTrue);
            final favRes = await ComicSource.find('s_401')!
                .favoriteData!
                .loadComic(1)
                .timeout(const Duration(seconds: 5));
            expect(favRes.error, isFalse, reason: favRes.errorMessage);
            expect(ComicSource.find('s_401')!.data['token'], 'tok_refreshed');

            // 3. Background WebDAV sync also completes immediately without waiting!
            resetSync();
            final dav = FakeWebdav();
            await dav.start();
            addTearDown(dav.stop);
            dav.files['/20.picadata'] = File(backupA).readAsBytesSync();
            expect(
              await Webdav.downloadData(dav.config)
                  .timeout(const Duration(seconds: 5)),
              isTrue,
            );

            // 4. Releasing stale updateProfile() returns restoredRetryMessage and
            //    never overwrites RestoredA.
            profileRelease.complete();
            final lateProfile =
                await slowProfile.timeout(const Duration(seconds: 5));
            expect(lateProfile.error, isTrue);
            expect(lateProfile.errorMessage, SessionGate.restoredRetryMessage);
            expect(PicacgNetwork().user?.name, 'RestoredA');
            expect(picacg.data['account'], ['picaA', 'passA']);
          }, createHttpClient: (ctx) => _RedirectHttpOverrides(server!.port).createHttpClient(ctx));
        });
      } finally {
        await tester.runAsync(() async => await server?.close(force: true));
      }
    });

    testWidgets(
        'Pre2 Suggestion 3: Closing EhLoginPage closes its DesktopWebview, and edit source during swap shows toast',
        (tester) async {
      const channel = MethodChannel('webview_window');
      const clientChannel = MethodChannel('webview_message/client_channel');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final closedIds = <int>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'isWebviewAvailable':
            return true;
          case 'create':
            return 301;
          case 'close':
            closedIds.add((call.arguments as Map)['viewId'] as int);
            return null;
          default:
            return null;
        }
      });
      messenger.setMockMethodCallHandler(clientChannel, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(clientChannel, null);
      });

      await tester.runAsync(() async {
        appdata.settings[82] = '111111';
        File('${App.dataPath}/comic_source/s_edit.js').writeAsStringSync(
            _customScript('http://127.0.0.1:1', 's_edit', 'SEdit3'));
        await ComicSource.reload();

        // Part A: Opening DesktopWebview on EhLoginPage then disposing page closes webview.
        await tester.pumpWidget(MaterialApp(
            navigatorKey: App.navigatorKey,
            builder: (_, child) => OverlayWidget(child!),
            home: const EhLoginPage()));
        await tester.pump();
        await tester.tap(find.text('在Webview中登录'));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(closedIds, isEmpty);

        await tester.pumpWidget(const MaterialApp(home: SizedBox()));
        await tester.pump();
        expect(closedIds, contains(301));

        // Part B: Tapping edit source during swap window shows restoringMessage toast.
        await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (_, child) => OverlayWidget(child!),
          home: const Scaffold(
            body: SingleChildScrollView(child: ComicSourceSettings()),
          ),
        ));
        await tester.pump();

        final swapEntered = Completer<void>();
        final swapRelease = Completer<void>();
        final swapFuture = SessionGate.runRestore(() async {
          swapEntered.complete();
          await swapRelease.future;
        });
        await swapEntered.future;
        try {
          await tester.ensureVisible(find.byIcon(Icons.edit_note));
          await tester.pump();
          await tester.tap(find.byIcon(Icons.edit_note));
          await tester.pump();
          expect(find.text(SessionGate.restoringMessage), findsOneWidget);
        } finally {
          swapRelease.complete();
          await swapFuture;
        }
      });
    });
  });

  group('Pre-audit 3 suggestions', () {
    testWidgets(
        'Pre3 Suggestion 1: Cold-start startup profile refresh hitting restore stays silent and auto-refreshes restored account',
        (tester) async {
      HttpServer? server;
      try {
        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final firstStarted = Completer<void>();
          final firstRelease = Completer<void>();
          final secondDone = Completer<void>();
          final seenTokens = <String>[];

          server!.listen((req) async {
            await req.drain<void>();
            if (req.uri.path == '/users/profile') {
              final auth = req.headers.value('authorization') ?? '';
              seenTokens.add(auth);
              if (seenTokens.length == 1) {
                if (!firstStarted.isCompleted) firstStarted.complete();
                await firstRelease.future;
                req.response.write(jsonEncode({
                  'code': 200,
                  'message': 'success',
                  'data': {
                    'user': {
                      '_id': 'idB',
                      'email': 'b@e.com',
                      'exp': 1,
                      'level': 1,
                      'name': 'StaleB',
                      'title': 'T',
                      'isPunched': true,
                      'slogan': '',
                      'character': ''
                    }
                  }
                }));
              } else {
                req.response.write(jsonEncode({
                  'code': 200,
                  'message': 'success',
                  'data': {
                    'user': {
                      '_id': 'idA',
                      'email': 'a@e.com',
                      'exp': 99,
                      'level': 9,
                      'name': 'FreshFromServerA',
                      'title': 'T',
                      'isPunched': true,
                      'slogan': '',
                      'character': ''
                    }
                  }
                }));
                if (!secondDone.isCompleted) secondDone.complete();
              }
            } else {
              req.response.statusCode = 404;
            }
            await req.response.close();
          });

          await HttpOverrides.runZoned(() async {
            appdata.settings[2] = '0';
            appdata.settings[6] = '0';
            appdata.settings[23] = '0';
            appdata.settings[45] = '';
            appdata.settings[82] = '111111';
            appdata.firstUse[3] = '1';

            // Export backup A (version 20) with logged-in account A.
            appdata.settings[46] = '20';
            await appdata.writeData(false);
            File('${App.dataPath}/comic_source/picacg.data').writeAsStringSync(
                jsonEncode({
              'account': ['picaA', 'passA'],
              'token': 'tok_A',
              'user': Profile('idA', '', 'a@e.com', 1, 1, 'CachedA', 'T', true, '', '').toJson(),
            }));
            final backupA = '${root.path}/pre3_s1_a.picadata';
            await exportDataToFile(false, backupA, version: 20);

            // Export logged-out backup (version 30).
            appdata.settings[46] = '30';
            await appdata.writeData(false);
            File('${App.dataPath}/comic_source/picacg.data')
                .writeAsStringSync(jsonEncode({'account': null}));
            final backupOut = '${root.path}/pre3_s1_out.picadata';
            await exportDataToFile(false, backupOut, version: 30);

            // Start locally on account B (version 5).
            File('${App.dataPath}/comic_source/picacg.data').writeAsStringSync(
                jsonEncode({
              'account': ['picaB', 'passB'],
              'token': 'tok_B',
              'user': Profile('idB', '', 'b@e.com', 1, 1, 'CachedB', 'T', true, '', '').toJson(),
            }));
            appdata.settings[46] = '5';
            await appdata.writeData(false);
            await ComicSource.reload();
            PicacgNetwork.syncSession();

            resetSync();
            final dav = FakeWebdav();
            await dav.start();
            addTearDown(dav.stop);
            dav.files['/20.picadata'] = File(backupA).readAsBytesSync();

            // Mount MainPage -> initState triggers cold-start _login() -> updateProfile().
            await tester.pumpWidget(MaterialApp(
              navigatorKey: App.navigatorKey,
              builder: (_, child) => OverlayWidget(child!),
              home: const MainPage(),
            ));
            await tester.pump();
            await firstStarted.future.timeout(const Duration(seconds: 5));

            // Background WebDAV sync restores account A while B's cold-start refresh is in-flight.
            expect(await Webdav.downloadData(dav.config), isTrue);

            // Release B's stale response.
            firstRelease.complete();
            await secondDone.future.timeout(const Duration(seconds: 5));
            await Future<void>.delayed(const Duration(milliseconds: 50));
            await tester.pump();

            // Must NEVER show "数据刚恢复，请重新登录" toast for background refresh.
            expect(find.text(SessionGate.restoredRetryMessage), findsNothing);
            expect(find.text(SessionGate.restoringMessage), findsNothing);
            // Must have refreshed automatically once with restored account A's token.
            expect(seenTokens, ['tok_B', 'tok_A']);
            expect(PicacgNetwork().user?.name, 'FreshFromServerA');

            // Unmount MainPage cleanly before checking logged-out restore case.
            await tester.pumpWidget(const MaterialApp(home: SizedBox()));
            await tester.pump();

            // Scenario 2: Restoring logged-out backup during cold-start refresh
            // stays silent and does NOT trigger a second /users/profile request.
            seenTokens.clear();
            final thirdStarted = Completer<void>();
            final thirdRelease = Completer<void>();
            await server!.close(force: true);
            server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
            server!.listen((req) async {
              await req.drain<void>();
              if (req.uri.path == '/users/profile') {
                seenTokens.add(req.headers.value('authorization') ?? '');
                if (!thirdStarted.isCompleted) thirdStarted.complete();
                await thirdRelease.future;
                req.response.write(jsonEncode({
                  'code': 200,
                  'message': 'success',
                  'data': {
                    'user': {
                      '_id': 'idA',
                      'email': 'a@e.com',
                      'exp': 1,
                      'level': 1,
                      'name': 'StaleA',
                      'title': 'T',
                      'isPunched': true,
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
              await tester.pumpWidget(MaterialApp(
                navigatorKey: App.navigatorKey,
                builder: (_, child) => OverlayWidget(child!),
                home: const MainPage(),
              ));
              await tester.pump();
              await thirdStarted.future.timeout(const Duration(seconds: 5));

              await importBackup(backupOut, manual: true);
              thirdRelease.complete();
              await Future<void>.delayed(const Duration(milliseconds: 100));
              await tester.pump();

              expect(find.text(SessionGate.restoredRetryMessage), findsNothing);
              expect(seenTokens, ['tok_A']);
              expect(picacg.isLogin, isFalse);

              await tester.pumpWidget(const MaterialApp(home: SizedBox()));
              await tester.pump();
            }, createHttpClient: (ctx) => _RedirectHttpOverrides(server!.port).createHttpClient(ctx));
          }, createHttpClient: (ctx) => _RedirectHttpOverrides(server!.port).createHttpClient(ctx));
        });
      } finally {
        await tester.runAsync(() async => await server?.close(force: true));
      }
    });

    test('Pre3 Suggestion 2: Stale JS instance never sends new account cookies; mutating requests fail with account switched while reads proceed anonymously',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';

      final epStep1Started = Completer<void>();
      final epStep1Release = Completer<void>();
      final favPostStep1Started = Completer<void>();
      final favPostStep1Release = Completer<void>();
      final favGetStep1Started = Completer<void>();
      final favGetStep1Release = Completer<void>();

      final epStep2Cookies = <String?>[];
      final favGetStep2Cookies = <String?>[];
      var favPostStep2Hits = 0;
      var newFavPostHits = 0;
      String? newFavPostCookie;

      server.listen((req) async {
        await req.drain<void>();
        switch (req.uri.path) {
          case '/ep_step1':
            if (!epStep1Started.isCompleted) epStep1Started.complete();
            await epStep1Release.future;
            req.response.write(jsonEncode({'ok': true}));
          case '/ep_step2':
            epStep2Cookies.add(req.headers.value(HttpHeaders.cookieHeader));
            req.response.write(jsonEncode({'images': ['$origin/page1.png']}));
          case '/fav_post_step1':
            if (!favPostStep1Started.isCompleted) favPostStep1Started.complete();
            await favPostStep1Release.future;
            req.response.write(jsonEncode({'csrf': 'tok1'}));
          case '/fav_post_step2':
            favPostStep2Hits++;
            req.response.write(jsonEncode({'ok': true}));
          case '/fav_get_step1':
            if (!favGetStep1Started.isCompleted) favGetStep1Started.complete();
            await favGetStep1Release.future;
            req.response.write(jsonEncode({'csrf': 'tok2'}));
          case '/fav_get_step2':
            favGetStep2Cookies.add(req.headers.value(HttpHeaders.cookieHeader));
            req.response.write(jsonEncode({'ok': true}));
          case '/fav_new':
            newFavPostHits++;
            newFavPostCookie = req.headers.value(HttpHeaders.cookieHeader);
            req.response.write(jsonEncode({'ok': true}));
          default:
            req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final script = '''
class StaleReqSrc extends ComicSource {
  name = "stale_req";
  key = "stale_req";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  url = "https://example.invalid/stale_req.js";
  account = {
    login: async (u, p) => "ok",
    logout: () => {},
  };
  comic = {
    loadEp: async (comicId, epId) => {
      if (epId === "two_step") {
        await Network.get("$origin/ep_step1");
        let leaked = await Network.getCookies("$origin");
        if (leaked && leaked.some(c => c.value === "acctA_secret")) {
          throw "leaked cookie via getCookies";
        }
        if (this.loadData("secret") === "tok_A") {
          throw "leaked data via loadData";
        }
      }
      let res = await Network.get("$origin/ep_step2");
      return { images: JSON.parse(res.body).images };
    },
  };
  favorites = {
    multiFolder: false,
    addOrDelFavorite: async (comicId, folderId, isAdding) => {
      if (comicId === "two_step_post") {
        await Network.get("$origin/fav_post_step1");
        await Network.post("$origin/fav_post_step2", {}, "del=1");
        return "ok";
      }
      if (comicId === "two_step_get") {
        await Network.get("$origin/fav_get_step1");
        await Network.get("$origin/fav_get_step2");
        return "ok";
      }
      let res = await Network.post("$origin/fav_new", {}, "ok=1");
      if (res.status !== 200) throw "failed";
      return "ok";
    },
    loadComics: async (page, folder) => ({ comics: [], maxPage: 1 }),
  };
}
''';

      // Export backup A with account A cookie and secret token.
      File('${App.dataPath}/comic_source/stale_req.js').writeAsStringSync(script);
      File('${App.dataPath}/comic_source/stale_req.data')
          .writeAsStringSync(jsonEncode({'account': ['acctA', 'passA'], 'secret': 'tok_A'}));
      jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'acctA_secret')..path = '/']);
      appdata.settings[46] = '20';
      await appdata.writeData(false);
      final backupA = '${root.path}/pre3_s2_a.picadata';
      await exportDataToFile(false, backupA);

      // Start locally on account B.
      File('${App.dataPath}/comic_source/stale_req.data')
          .writeAsStringSync(jsonEncode({'account': ['acctB', 'passB'], 'secret': 'tok_B'}));
      jar.deleteAll();
      jar.saveFromResponse(Uri.parse(origin), [Cookie('sid', 'acctB_old')..path = '/']);
      await ComicSource.reload();

      final oldSrc = ComicSource.find('stale_req')!;
      final epFuture = oldSrc.loadComicPages!('1', 'two_step');
      final favPostFuture = oldSrc.favoriteData!.addOrDelFavorite!('two_step_post', '', false);
      final favGetFuture = oldSrc.favoriteData!.addOrDelFavorite!('two_step_get', '', false);
      await Future.wait([
        epStep1Started.future,
        favPostStep1Started.future,
        favGetStep1Started.future,
      ]);

      // Restore account A while all three old-instance calls are mid-flight.
      await importBackup(backupA, manual: true);

      // Release step 1 of all three old calls.
      epStep1Release.complete();
      favPostStep1Release.complete();
      favGetStep1Release.complete();

      final epRes = await epFuture.timeout(const Duration(seconds: 5));
      final favPostRes = await favPostFuture.timeout(const Duration(seconds: 5));
      final favGetRes = await favGetFuture.timeout(const Duration(seconds: 5));

      // 1. Read (loadEp) completes cleanly without sending acctA_secret cookie or reading tok_A!
      expect(epRes.error, isFalse, reason: epRes.errorMessage);
      expect(epRes.data, ['$origin/page1.png']);
      expect(epStep2Cookies, hasLength(1));
      expect(epStep2Cookies.single ?? '', isNot(contains('acctA_secret')));

      // 2. POST mutation is blocked before hitting server and returns account switched!
      expect(favPostRes.error, isTrue);
      expect(favPostRes.errorMessage, contains('账号已切换，请重试'));
      expect(favPostStep2Hits, 0);

      // 3. GET-based favorite mutation never carries acctA_secret and still reports account switched!
      expect(favGetRes.error, isTrue);
      expect(favGetRes.errorMessage, contains('账号已切换，请重试'));
      for (final c in favGetStep2Cookies) {
        expect(c ?? '', isNot(contains('acctA_secret')));
      }

      // 3. New instance after restore still sends acctA_secret normally!
      final newSrc = ComicSource.find('stale_req')!;
      final freshFav = await newSrc.favoriteData!.addOrDelFavorite!('fresh', '', true);
      expect(freshFav.error, isFalse, reason: freshFav.errorMessage);
      expect(newFavPostHits, 1);
      expect(newFavPostCookie, contains('sid=acctA_secret'));
    });

    test('Pre3 Suggestion 3: ComicSource.loadMissing recognizes already-loaded sources across mixed path separators without duplicate key error',
        () async {
      const origin = 'http://127.0.0.1:1';
      final installed = await ComicSourceParser().createAndParse(
        _customScript(origin, 's_mixed', 'SMixedPath'),
        's_mixed.js',
      );
      ComicSource.sources.add(installed);
      final beforeInstanceId = installed.jsInstanceId;

      File('${App.dataPath}/comic_source/s_missing.js').writeAsStringSync(
          _customScript(origin, 's_missing', 'SMissingPath'));

      final beforeLogs = LogManager.logs.length;
      await ComicSource.loadMissing();

      final newLogs = LogManager.logs.sublist(beforeLogs);
      expect(
        newLogs.where((l) => l.content.contains('already exists')),
        isEmpty,
        reason: 'Unexpected duplicate-key parse logs: '
            '${newLogs.map((l) => l.content).toList()}',
      );
      expect(ComicSource.find('s_mixed')?.jsInstanceId, beforeInstanceId);
      expect(ComicSource.find('s_missing'), isNotNull);
    });
  });
}
