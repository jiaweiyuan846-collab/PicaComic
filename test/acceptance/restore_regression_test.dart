@Timeout(Duration(minutes: 2))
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
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';
import 'package:pica_comic/tools/io_tools.dart';

import '../fake_webdav.dart';

class _LocalJm extends JmNetwork {
  _LocalJm(this.baseUrl) : super.create();

  @override
  final String baseUrl;
}

class _CountingHttpClient extends Fake implements HttpClient {
  final calls = <Uri>[];

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    calls.add(url);
    throw SocketException('Blocked network call to $url');
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);

  @override
  void close({bool force = false}) {}
}

final class _FailSettingsWriteOverrides extends IOOverrides {
  @override
  File createFile(String path) {
    final raw = super.createFile(path);
    final norm = path.replaceAll('\\', '/');
    if (norm.endsWith('/settings') || norm.endsWith('/settings.tmp')) {
      return _BlockedWriteFile(raw);
    }
    return raw;
  }
}

class _BlockedWriteFile implements File {
  _BlockedWriteFile(this._inner);
  final File _inner;

  @override
  Future<File> writeAsString(String contents,
      {FileMode mode = FileMode.write,
      Encoding encoding = utf8,
      bool flush = false}) async {
    throw const FileSystemException('Simulated settings write failure');
  }

  @override
  void writeAsStringSync(String contents,
      {FileMode mode = FileMode.write,
      Encoding encoding = utf8,
      bool flush = false}) {
    throw const FileSystemException('Simulated settings write failure');
  }

  @override
  Future<File> writeAsBytes(List<int> bytes,
      {FileMode mode = FileMode.write, bool flush = false}) async {
    throw const FileSystemException('Simulated settings write failure');
  }

  @override
  void writeAsBytesSync(List<int> bytes,
      {FileMode mode = FileMode.write, bool flush = false}) {
    throw const FileSystemException('Simulated settings write failure');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError('Unexpected File call: ${invocation.memberName}');
  }

  @override
  String get path => _inner.path;
  @override
  bool existsSync() => _inner.existsSync();
  @override
  Uint8List readAsBytesSync() => _inner.readAsBytesSync();
  @override
  void deleteSync({bool recursive = false}) =>
      _inner.deleteSync(recursive: recursive);
  @override
  File renameSync(String newPath) => _inner.renameSync(newPath);
}

void main() {
  late Directory root;
  late SingleInstanceCookieJar jar;
  final originalJm = jmNetwork;
  final originalNhBase = NhentaiNetwork().baseUrl;
  HttpOverrides? prevHttp;

  Future<void> resetEnvironment() async {
    final dir = Directory('${App.dataPath}/comic_source');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    appdata.settings[31] = 'https://ht.example.invalid';
    appdata.settings[82] = '111111';
    for (final s in ComicSource.builtIn) {
      s.data = {};
    }
    ComicSource.sources = [];
    jar.deleteAll();
    PicacgNetwork.cache = null;
    EhNetwork.cache = null;
    JmNetwork.cache = null;
    jmNetwork = originalJm;
    NhentaiNetwork().baseUrl = originalNhBase;
    NhentaiNetwork().logged = false;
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
    appdata.settings[20] = '0';
    appdata.settings[31] = 'https://ht.example.invalid';
    appdata.settings[37] = '0';
    appdata.settings[58] = '0';
    appdata.settings[88] = '0';
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    jar = SingleInstanceCookieJar('${App.dataPath}/cookies.db');
    await JsEngine().init();
    await NhentaiNetwork().init();
  });

  setUp(() async {
    await resetEnvironment();
  });

  tearDownAll(() {
    HttpOverrides.global = prevHttp;
    NhentaiNetwork().baseUrl = originalNhBase;
    PicacgNetwork.cache = null;
    EhNetwork.cache = null;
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

  group('1. Disabled built-in sources send 0 network requests', () {
    test('disabled JM sends 0 requests on cold start, reload, and restore',
        () async {
      final hits = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        hits.add('${req.method} ${req.uri.path} $body');
        req.response.statusCode = 500;
        await req.response.close();
      });

      final localJm = _LocalJm('http://127.0.0.1:${server.port}');
      JmNetwork.cache = localJm;
      jmNetwork = localJm;

      // Save JM account on disk, then disable JM switch.
      jm.data = {'account': ['jm_user', 'jm_pass'], 'name': 'jm_user', 'id': 1};
      await jm.saveData();
      appdata.appSettings.setComicSourceEnabled('jm', false);
      final backupPath = '${root.path}/jm_disabled.picadata';
      await exportDataToFile(false, backupPath);

      // Simulate cold start.
      jm.data = {};
      ComicSource.sources = [];
      await ComicSource.init();
      await JmNetwork().init();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(ComicSource.find('jm'), isNull);
      expect(jm.isLogin, isFalse);
      expect(hits, isEmpty, reason: 'Disabled JM sent requests on cold start: $hits');

      // Reload & restore must also send 0 requests.
      await ComicSource.reload();
      await importBackup(backupPath, manual: true);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(ComicSource.find('jm'), isNull);
      expect(jm.isLogin, isFalse);
      expect(hits, isEmpty, reason: 'Disabled JM sent requests on reload/restore: $hits');
    });

    test('disabled PicACG sends 0 requests on cold start, reload, and restore',
        () async {
      picacg.data = {
        'account': ['p_user', 'p_pass'],
        'token': 'saved_token',
        'user': Profile('1', '', '', 0, 1, 'p_user', '', false, '', '').toJson(),
      };
      await picacg.saveData();
      appdata.appSettings.setComicSourceEnabled('picacg', false);
      final backupPath = '${root.path}/pica_disabled.picadata';
      await exportDataToFile(false, backupPath);

      final probe = _CountingHttpClient();
      await HttpOverrides.runZoned(() async {
        picacg.data = {};
        ComicSource.sources = [];
        await ComicSource.init();
        await PicacgNetwork().updateProfile();
        await ComicSource.reload();
        await importBackup(backupPath, manual: true);
        await PicacgNetwork().updateProfile();
      }, createHttpClient: (_) => probe);

      expect(ComicSource.find('picacg'), isNull);
      expect(picacg.isLogin, isFalse);
      expect(PicacgNetwork().token, isEmpty);
      expect(probe.calls, isEmpty,
          reason: 'Disabled PicACG sent requests: ${probe.calls}');
    });

    test('disabled EHentai stays unloaded with 0 requests and preserves disk cookies',
        () async {
      final ehUri = Uri.https('e-hentai.org', '/');
      ehentai.data = {'account': 'ok', 'name': 'eh_user'};
      await ehentai.saveData();
      jar.saveFromResponse(ehUri, [
        Cookie('ipb_member_id', '42')..domain = '.e-hentai.org',
        Cookie('ipb_pass_hash', 'hash')..domain = '.e-hentai.org',
      ]);
      appdata.appSettings.setComicSourceEnabled('ehentai', false);
      final backupPath = '${root.path}/eh_disabled.picadata';
      await exportDataToFile(false, backupPath);

      ehentai.data = {};
      ComicSource.sources = [];
      await ComicSource.init();
      await ComicSource.reload();
      await importBackup(backupPath, manual: true);

      expect(ComicSource.find('ehentai'), isNull);
      expect(ehentai.isLogin, isFalse);
      expect(EhNetwork.cache, isNull);
      expect(
        jar.loadForRequest(ehUri).any((c) => c.name == 'ipb_member_id'),
        isTrue,
        reason: 'Disabling EH must not destroy saved disk cookies',
      );
    });

    test('disabled HTManga stays unloaded with 0 requests and preserves disk cookies',
        () async {
      final hits = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        hits.add(req.uri.path);
        req.response.statusCode = 500;
        await req.response.close();
      });
      final origin = 'http://127.0.0.1:${server.port}';
      appdata.settings[31] = origin;
      htManga.data = {'account': ['ht_u', 'ht_p'], 'name': 'ht_u'};
      await htManga.saveData();
      jar.saveFromResponse(Uri.parse(origin), [Cookie('ht_sid', 'keep')]);
      appdata.appSettings.setComicSourceEnabled('htmanga', false);
      final backupPath = '${root.path}/ht_disabled.picadata';
      await exportDataToFile(false, backupPath);

      htManga.data = {};
      ComicSource.sources = [];
      await ComicSource.init();
      await ComicSource.reload();
      await importBackup(backupPath, manual: true);

      expect(ComicSource.find('htmanga'), isNull);
      expect(htManga.isLogin, isFalse);
      expect(hits, isEmpty);
      expect(
        jar.loadForRequest(Uri.parse(origin)).any((c) => c.name == 'ht_sid'),
        isTrue,
        reason: 'Disabling HT must not destroy saved disk cookies',
      );
    });

    test('disabled NHentai stays unloaded with 0 requests and preserves disk cookies',
        () async {
      final hits = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        hits.add(req.uri.path);
        req.response.statusCode = 500;
        await req.response.close();
      });
      final nh = NhentaiNetwork();
      nh.baseUrl = 'http://127.0.0.1:${server.port}';
      nhentai.data = {'account': 'ok'};
      await nhentai.saveData();
      jar.saveFromResponse(Uri.parse(nh.baseUrl), [Cookie('sessionid', 'keep_nh')]);
      appdata.appSettings.setComicSourceEnabled('nhentai', false);
      final backupPath = '${root.path}/nh_disabled.picadata';
      await exportDataToFile(false, backupPath);

      nhentai.data = {};
      nh.logged = false;
      ComicSource.sources = [];
      await ComicSource.init();
      await ComicSource.reload();
      await importBackup(backupPath, manual: true);

      expect(ComicSource.find('nhentai'), isNull);
      expect(nhentai.isLogin, isFalse);
      expect(nh.logged, isFalse);
      expect(hits, isEmpty);
      expect(
        jar.loadForRequest(Uri.parse(nh.baseUrl)).any((c) => c.name == 'sessionid'),
        isTrue,
        reason: 'Disabling NH must not destroy saved disk cookies',
      );
    });
  });

  test('2. Custom JS loadEp in-flight during restore and rollback never hangs reader or download',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final epHold = <Completer<void>>[];
    final epArrived = <Completer<void>>[];
    var holdNextEp = true;
    server.listen((req) async {
      await req.drain<void>();
      if (req.uri.path == '/ep') {
        if (holdNextEp) {
          final arrived = Completer<void>();
          final release = Completer<void>();
          epArrived.add(arrived);
          epHold.add(release);
          arrived.complete();
          await release.future;
        }
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'images': ['http://127.0.0.1:${server.port}/page.png']
          }));
      } else {
        req.response
          ..headers.contentType = ContentType('image', 'png')
          ..contentLength = png.length
          ..add(png);
      }
      await req.response.close();
    });

    final origin = 'http://127.0.0.1:${server.port}';
    final script = '''
class EpSource extends ComicSource {
  name = "EpSource";
  key = "ep_js";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  url = "https://example.invalid/ep.js";
  comic = {
    loadEp: async (comicId, epId) => {
      let res = await Network.get("$origin/ep");
      return JSON.parse(res.body);
    },
  };
}
''';
    File('${App.dataPath}/comic_source/ep_js.js').writeAsStringSync(script);
    File('${App.dataPath}/comic_source/ep_js.data')
        .writeAsStringSync(jsonEncode({'tag': 'v1'}));
    await ComicSource.reload();
    final backupPath = '${root.path}/ep_backup.picadata';
    await exportDataToFile(false, backupPath);

    final manager = DownloadManager();
    appdata.settings[22] = createLibrary().path;
    await manager.init();
    addTearDown(() async {
      if (manager.isDownloading) manager.pause();
      await manager.idle;
      manager.dispose();
      await deleteLibraries();
      await CacheManager().clear();
    });

    // Start both a reader loadEp and a real custom download while /ep is held.
    final readerFuture = ComicSource.find('ep_js')!.loadComicPages!('1', '1');
    manager.addCustomDownload(
      const ComicInfoData('Book', '', '', '', {}, {'1': 'Ch1'}, null, null, 0,
          null, 'ep_js', '1'),
      [0],
    );
    await until(() => epArrived.length >= 2);

    // Import backup containing the same custom source mid-flight.
    await importBackup(backupPath, manual: true);

    // Release held /ep responses: neither reader nor download may hang or fail with JSValue released.
    holdNextEp = false;
    for (final c in epHold) {
      if (!c.isCompleted) c.complete();
    }
    final readerRes = await readerFuture.timeout(const Duration(seconds: 10));
    expect(readerRes.error, isFalse, reason: readerRes.errorMessage);
    expect(readerRes.data, ['$origin/page.png']);

    await until(() => !manager.isDownloading);
    await manager.idle;
    expect(manager.error, isFalse);
    expect(manager.isQueued('ep_js-1'), isFalse);
    expect(manager.isExists('ep_js-1'), isTrue);

    // Reader retry after restore works cleanly.
    final retryRes = await ComicSource.find('ep_js')!
        .loadComicPages!('1', '1')
        .timeout(const Duration(seconds: 10));
    expect(retryRes.error, isFalse, reason: retryRes.errorMessage);

    // Now test failed import rollback while another loadEp is in-flight.
    epArrived.clear();
    epHold.clear();
    holdNextEp = true;
    final rollbackReader = ComicSource.find('ep_js')!.loadComicPages!('1', '1');
    await until(() => epArrived.isNotEmpty);
    await expectLater(
      IOOverrides.runWithIOOverrides(
        () => importBackup(backupPath, manual: true),
        _FailSettingsWriteOverrides(),
      ),
      throwsA(isA<FileSystemException>()),
    );
    holdNextEp = false;
    for (final c in epHold) {
      if (!c.isCompleted) c.complete();
    }
    final rollbackRes =
        await rollbackReader.timeout(const Duration(seconds: 10));
    expect(rollbackRes.error, isFalse, reason: rollbackRes.errorMessage);
    expect(ComicSource.find('ep_js'), isNotNull);
  });

  test('3. Custom JS onImageLoad onResponse followed by restore and rollback has no reference leak',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      await req.drain<void>();
      req.response
        ..headers.contentType = ContentType('image', 'png')
        ..contentLength = png.length
        ..add(png);
      await req.response.close();
    });
    addTearDown(() async => CacheManager().clear());

    final origin = 'http://127.0.0.1:${server.port}';
    const script = '''
class ImgSource extends ComicSource {
  name = "ImgSource";
  key = "img_js";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  url = "https://example.invalid/img.js";
  comic = {
    onImageLoad: (url, comicId, epId) => {
      return {
        url: url,
        onResponse: function() { return new Uint8Array(arguments).buffer; },
      };
    },
    onThumbnailLoad: (url) => {
      return {
        url: url,
        onResponse: function() { return new Uint8Array(arguments).buffer; },
      };
    },
  };
}
''';
    File('${App.dataPath}/comic_source/img_js.js').writeAsStringSync(script);
    File('${App.dataPath}/comic_source/img_js.data')
        .writeAsStringSync(jsonEncode({'ok': 1}));
    await ComicSource.reload();
    final backupPath = '${root.path}/img_backup.picadata';
    await exportDataToFile(false, backupPath);

    // Read a custom image and thumbnail that return JS onResponse callbacks.
    final beforeImg = await ImageManager()
        .getCustomImage('$origin/p1.png', '1', '1', 'img_js')
        .toList()
        .timeout(const Duration(seconds: 10));
    expect(beforeImg.last.finished, isTrue);
    expect(beforeImg.last.getFile().readAsBytesSync(), png);

    final beforeThumb = await ImageManager()
        .getCustomThumbnail('$origin/t1.png', 'img_js')
        .toList()
        .timeout(const Duration(seconds: 10));
    expect(beforeThumb.last.finished, isTrue);

    // Import backup immediately after reading images.
    await importBackup(backupPath, manual: true);
    expect(JsEngine.isOpen, isTrue);
    expect(ComicSource.find('img_js'), isNotNull);

    // Reading another image and thumbnail after restore must succeed.
    final afterImg = await ImageManager()
        .getCustomImage('$origin/p2.png', '1', '1', 'img_js')
        .toList()
        .timeout(const Duration(seconds: 10));
    expect(afterImg.last.finished, isTrue);
    expect(afterImg.last.getFile().readAsBytesSync(), png);

    final afterThumb = await ImageManager()
        .getCustomThumbnail('$origin/t2.png', 'img_js')
        .toList()
        .timeout(const Duration(seconds: 10));
    expect(afterThumb.last.finished, isTrue);

    // Failed import rollback also preserves JS engine and custom source.
    await expectLater(
      IOOverrides.runWithIOOverrides(
        () => importBackup(backupPath, manual: true),
        _FailSettingsWriteOverrides(),
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(JsEngine.isOpen, isTrue);
    expect(ComicSource.find('img_js'), isNotNull);
    final postRollback = await ImageManager()
        .getCustomImage('$origin/p3.png', '1', '1', 'img_js')
        .toList()
        .timeout(const Duration(seconds: 10));
    expect(postRollback.last.finished, isTrue);
  });

  testWidgets(
      '4. Re-enabling all 5 built-in sources after restore while disabled rebuilds sessions',
      (tester) async {
    late HttpServer nhServer;
    late String nhOrigin;
    final nhHits = <String?>[];
    final backupPath = '${root.path}/reenable_all5.picadata';
    final ehUri = Uri.https('e-hentai.org', '/');
    final htUri = Uri.parse('https://ht.example.invalid');
    final jmOrigin = Uri.parse('http://127.0.0.1:9997');
    final localJm = _LocalJm(jmOrigin.origin);
    JmNetwork.cache = localJm;
    jmNetwork = localJm;

    await tester.runAsync(() async {
      nhServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      nhOrigin = 'http://127.0.0.1:${nhServer.port}';
      nhServer.listen((req) async {
        await req.drain<void>();
        nhHits.add(req.headers.value(HttpHeaders.cookieHeader));
        req.response
          ..headers.contentType = ContentType.html
          ..write('<html><body></body></html>');
        await req.response.close();
      });

      // Build a backup where all 5 built-in sources are disabled in settings[82]
      // yet carry saved logged-in account A data & cookies on disk.
      NhentaiNetwork().baseUrl = nhOrigin;
      picacg.data = {
        'account': ['pA', 'pass'],
        'token': 'tok_pA',
        'user': Profile('1', '', '', 0, 1, 'pA', '', false, '', '').toJson(),
      };
      await picacg.saveData();
      ehentai.data = {
        'account': 'ok',
        'name': 'ehA',
        'favoriteNames': List.generate(10, (i) => 'EhA$i'),
      };
      await ehentai.saveData();
      jar.saveFromResponse(ehUri, [
        Cookie('ipb_member_id', '111')..domain = '.e-hentai.org',
        Cookie('ipb_pass_hash', 'hashA')..domain = '.e-hentai.org',
      ]);
      jm.data = {'account': ['jmA', 'pass'], 'name': 'jmA', 'id': 1};
      await jm.saveData();
      htManga.data = {'account': ['htA', 'pass'], 'name': 'htA'};
      await htManga.saveData();
      jar.saveFromResponse(htUri, [Cookie('ht_sid', 'htA')]);
      nhentai.data = {'account': 'ok'};
      await nhentai.saveData();
      jar.saveFromResponse(Uri.parse(nhOrigin), [Cookie('sessionid', 'nhA')]);

      appdata.settings[82] = '000000';
      await exportDataToFile(false, backupPath);

      // Put stale local state (logged out / old B sessions) before restore.
      jar.deleteAll();
      for (final s in [picacg, ehentai, jm, htManga, nhentai]) {
        s.data = {};
        await s.saveData();
      }
      await localJm.cookieJar.saveFromResponse(jmOrigin, [Cookie('AVS', 'stale_B')]);
      NhentaiNetwork().logged = false;
      ComicSource.sources = [];

      // Restore while all 5 built-in sources are disabled.
      await importBackup(backupPath, manual: true);
      expect(NhentaiNetwork().logged, isFalse);
      expect(ComicSource.sources, isEmpty);
    });
    addTearDown(() => tester.runAsync(() => nhServer.close(force: true)));

    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold(
            body: SingleChildScrollView(child: ComicSourceSettings()))));
    await tester.pumpAndSettle();

    // Toggle all 5 built-in sources ON through ComicSourceSettings switches.
    for (final key in ['picacg', 'ehentai', 'jm', 'htmanga', 'nhentai']) {
      final title = ComicSource.builtIn.firstWhere((e) => e.key == key).name;
      final tile = find.widgetWithText(ListTile, title);
      await tester.ensureVisible(tile);
      final sw = find.descendant(of: tile, matching: find.byType(Switch));
      final onChanged = tester.widget<Switch>(sw).onChanged!;
      await tester.runAsync(() async {
        onChanged(true);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
    }

    // Verify every single built-in source rebuilt its session from restored disk data.
    expect(picacg.isLogin, isTrue);
    expect(PicacgNetwork().token, 'tok_pA');
    expect(PicacgNetwork().user?.name, 'pA');

    expect(ehentai.isLogin, isTrue);
    expect(EhNetwork().id, '111');
    expect(EhNetwork().folderNames.first, 'EhA0');

    expect(jm.isLogin, isTrue);
    expect(jm.data['name'], 'jmA');
    final jmCookies = await tester.runAsync(() => localJm.cookieJar.loadForRequest(jmOrigin));
    expect(jmCookies, isEmpty);

    expect(htManga.isLogin, isTrue);
    expect(htManga.data['name'], 'htA');
    expect(jar.loadForRequest(htUri).map((c) => '${c.name}=${c.value}'),
        contains('ht_sid=htA'));

    expect(nhentai.isLogin, isTrue);
    expect(NhentaiNetwork().logged, isTrue);
    final nhFav = await tester.runAsync(() => NhentaiNetwork().getFavorites(1));
    expect(nhFav!.error, isFalse, reason: nhFav.errorMessage);
    expect(nhHits, isNotEmpty);
    expect(nhHits.first, contains('sessionid=nhA'));
  });
}
