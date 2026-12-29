@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/built_in/ht_manga.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/ecb.dart';

import '../fake_webdav.dart';

String _jmEncrypt(String plain, String secret) {
  final keyHash = md5.convert(utf8.encode(secret)).toString();
  final keyBytes = Uint8List.fromList(utf8.encode(keyHash));
  final raw = utf8.encode(plain);
  final pad = 16 - (raw.length % 16);
  final input = Uint8List(raw.length + pad)
    ..setAll(0, raw)
    ..fillRange(raw.length, raw.length + pad, pad);
  final cipher = ECBBlockCipher(AESEngine())..init(true, KeyParameter(keyBytes));
  final out = Uint8List(input.length);
  for (var offset = 0; offset < input.length; offset += 16) {
    cipher.processBlock(input, offset, out, offset);
  }
  return base64Encode(out);
}

class _DelayedPica extends Fake implements PicacgNetwork {
  final started = Completer<void>();
  final reply = Completer<Res<Profile>>();
  @override
  Profile? user;

  @override
  Future<Res<String>> login(String email, String password) async =>
      const Res('new-tok');

  @override
  Future<Res<Profile>> getProfile([bool log = true, String? candidate]) {
    if (!started.isCompleted) started.complete();
    return reply.future;
  }
}

class _LocalJm extends JmNetwork {
  _LocalJm(this.baseUrl) : super.create();

  @override
  final String baseUrl;
}

final class _SyncInterceptOverrides extends IOOverrides {
  _SyncInterceptOverrides({this.onSourceReplaced, this.failSettingsWrite = false});

  final void Function()? onSourceReplaced;
  final bool failSettingsWrite;
  bool _notified = false;

  @override
  Directory createDirectory(String path) => _WatchedDir(
        super.createDirectory(path),
        onRename: (from, to) {
          final normTo = to.replaceAll('\\', '/');
          if (!_notified && normTo.endsWith('/comic_source')) {
            _notified = true;
            onSourceReplaced?.call();
          }
        },
      );

  @override
  File createFile(String path) {
    final raw = super.createFile(path);
    final norm = path.replaceAll('\\', '/');
    if (failSettingsWrite &&
        (norm.endsWith('/settings') || norm.endsWith('/settings.tmp'))) {
      return _FailingWriteFile(raw);
    }
    return raw;
  }
}

class _WatchedDir implements Directory {
  _WatchedDir(this._inner, {this.onRename});

  final Directory _inner;
  final void Function(String from, String to)? onRename;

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
  Directory renameSync(String newPath) {
    final res = _inner.renameSync(newPath);
    onRename?.call(_inner.path, newPath);
    return res;
  }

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

class _FailingWriteFile implements File {
  _FailingWriteFile(this._inner);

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
  String get path => _inner.path;
  @override
  Uri get uri => _inner.uri;
  @override
  bool get isAbsolute => _inner.isAbsolute;
  @override
  File get absolute => _inner.absolute;
  @override
  Directory get parent => _inner.parent;
  @override
  bool existsSync() => _inner.existsSync();
  @override
  Future<bool> exists() => _inner.exists();
  @override
  Uint8List readAsBytesSync() => _inner.readAsBytesSync();
  @override
  Future<Uint8List> readAsBytes() => _inner.readAsBytes();
  @override
  String readAsStringSync({Encoding encoding = utf8}) =>
      _inner.readAsStringSync(encoding: encoding);
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _inner.readAsString(encoding: encoding);
  @override
  List<String> readAsLinesSync({Encoding encoding = utf8}) =>
      _inner.readAsLinesSync(encoding: encoding);
  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) =>
      _inner.readAsLines(encoding: encoding);
  @override
  int lengthSync() => _inner.lengthSync();
  @override
  Future<int> length() => _inner.length();
  @override
  DateTime lastAccessedSync() => _inner.lastAccessedSync();
  @override
  Future<DateTime> lastAccessed() => _inner.lastAccessed();
  @override
  DateTime lastModifiedSync() => _inner.lastModifiedSync();
  @override
  Future<DateTime> lastModified() => _inner.lastModified();
  @override
  void createSync({bool recursive = false, bool exclusive = false}) =>
      _inner.createSync(recursive: recursive, exclusive: exclusive);
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) =>
      _inner.create(recursive: recursive, exclusive: exclusive);
  @override
  File copySync(String newPath) => _inner.copySync(newPath);
  @override
  Future<File> copy(String newPath) => _inner.copy(newPath);
  @override
  void deleteSync({bool recursive = false}) =>
      _inner.deleteSync(recursive: recursive);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _inner.delete(recursive: recursive);
  @override
  File renameSync(String newPath) => _inner.renameSync(newPath);
  @override
  Future<File> rename(String newPath) => _inner.rename(newPath);
  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) =>
      _inner.openSync(mode: mode);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _inner.open(mode: mode);
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      _inner.openRead(start, end);
  @override
  IOSink openWrite({FileMode mode = FileMode.write, Encoding encoding = utf8}) =>
      _inner.openWrite(mode: mode, encoding: encoding);
  @override
  void setLastAccessedSync(DateTime time) => _inner.setLastAccessedSync(time);
  @override
  Future setLastAccessed(DateTime time) => _inner.setLastAccessed(time);
  @override
  void setLastModifiedSync(DateTime time) => _inner.setLastModifiedSync(time);
  @override
  Future setLastModified(DateTime time) => _inner.setLastModified(time);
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

void main() {
  late Directory root;
  late SingleInstanceCookieJar jar;
  final originalJm = jmNetwork;
  final originalNhBase = NhentaiNetwork().baseUrl;
  HttpOverrides? prevHttp;

  Future<void> clearAllSourceFiles() async {
    final dir = Directory('${App.dataPath}/comic_source');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    for (final s in ComicSource.builtIn) {
      s.data = {};
    }
    ComicSource.sources = List.of(ComicSource.builtIn);
    jar.deleteAll();
    PicacgNetwork.cache = null;
    EhNetwork.cache = null;
    NhentaiNetwork().logged = false;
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
    await clearAllSourceFiles();
    appdata.settings[31] = 'https://ht.example.invalid';
    NhentaiNetwork().baseUrl = originalNhBase;
    JmNetwork.cache = null;
    jmNetwork = originalJm;
    await jmNetwork.logout();
  });

  tearDownAll(() {
    HttpOverrides.global = prevHttp;
    NhentaiNetwork().baseUrl = originalNhBase;
    PicacgNetwork.cache = null;
    EhNetwork.cache = null;
    JmNetwork.cache = null;
    jmNetwork = originalJm;
    JsEngine().dispose();
    jar.dispose();
    SingleInstanceCookieJar.instance = null;
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows SQLite lock on exit.
    }
  });

  test('1. PicACG in-flight relogin cannot write back after importing logged-out backup',
      () async {
    // Export a backup where PicACG is explicitly logged out on disk.
    picacg.data = {'account': null};
    await picacg.saveData();
    final loggedOutBackup = '${root.path}/pica_logged_out.picadata';
    await exportDataToFile(false, loggedOutBackup);

    // Log in PicACG and start an in-flight relogin stuck at getProfile.
    final fakePica = _DelayedPica();
    PicacgNetwork.cache = fakePica;
    picacg.data = {
      'account': ['userA', 'passA'],
      'token': 'old-tok',
      'user': Profile('1', '', '', 0, 1, 'userA', '', false, '', '').toJson(),
    };
    await picacg.saveData();

    final pending = picacg.reLogin();
    await fakePica.started.future;

    // Import logged-out backup; release the late getProfile right after
    // comic_source files are swapped while the rest of importBackup awaits.
    await IOOverrides.runWithIOOverrides(
      () => importBackup(loggedOutBackup, manual: true),
      _SyncInterceptOverrides(onSourceReplaced: () {
        if (!fakePica.reply.isCompleted) {
          fakePica.reply.complete(
              Res(Profile('1', '', '', 0, 1, 'userA', '', false, '', '')));
        }
      }),
    );

    expect(await pending, isFalse);
    expect(picacg.isLogin, isFalse);
    expect(PicacgNetwork().token, isEmpty);
    expect(PicacgNetwork().user, isNull);

    // Cold reload from disk must still be logged out.
    picacg.data = {};
    await picacg.loadData();
    expect(picacg.isLogin, isFalse);
    expect(picacg.data['token'], isNull);
  });

  test('2. JM restore to account A drops account B memory session on unfavorite',
      () async {
    final seenCookies = <(String, String?)>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final cookie = req.headers.value(HttpHeaders.cookieHeader);
      seenCookies.add((req.uri.path, cookie));
      final tokenParam = req.headers.value('tokenparam') ?? '';
      final now = tokenParam.isNotEmpty
          ? tokenParam.split(',').first
          : '${DateTime.now().millisecondsSinceEpoch ~/ 1000}';
      if (req.uri.path == '/login') {
        final fields = Uri.splitQueryString(body);
        final user = fields['username']!;
        final sess = user == 'acctA' ? 'session_a' : 'session_b';
        final payload = jsonEncode({'username': user, 'uid': user == 'acctA' ? 1 : 2});
        req.response
          ..cookies.add(Cookie('AVS', sess))
          ..write(jsonEncode({'data': _jmEncrypt(payload, '$now${JmNetwork.kJmSecret}')}));
      } else if (req.uri.path == '/setting') {
        final payload = jsonEncode({'img_host': 'cdn.example.invalid'});
        req.response.write(jsonEncode(
            {'data': _jmEncrypt(payload, '$now${JmNetwork.kJmSecret}')}));
      } else if (req.uri.path == '/favorite') {
        if (cookie == null || !cookie.contains('AVS=')) {
          req.response
            ..statusCode = 401
            ..write(jsonEncode({'errorMsg': '請先登入會員'}));
        } else {
          final payload = jsonEncode({'type': 'del'});
          req.response.write(jsonEncode(
              {'data': _jmEncrypt(payload, '$now${JmNetwork.kJmSecret}')}));
        }
      }
      await req.response.close();
    });

    final origin = 'http://127.0.0.1:${server.port}';
    final client = _LocalJm(origin);
    JmNetwork.cache = client;
    jmNetwork = client;

    // Login account A and export backup A.
    expect((await jm.account!.login!('acctA', 'passA')).success, isTrue);
    final backupA = '${root.path}/jm_a.picadata';
    await exportDataToFile(false, backupA);

    // Switch to account B so JM memory cookieJar holds session_b.
    expect((await jm.account!.login!('acctB', 'passB')).success, isTrue);
    expect(jm.data['name'], 'acctB');
    seenCookies.clear();

    // Restore backup A, then immediately unfavorite on platform.
    await importBackup(backupA, manual: true);
    expect(jm.data['name'], 'acctA');
    final res = await jm.favoriteData!.addOrDelFavorite!('123', '0', false);

    // Server must NEVER receive account B's session cookie.
    final leakedB = seenCookies
        .where((e) => (e.$2 ?? '').contains('session_b'))
        .toList();
    expect(leakedB, isEmpty, reason: 'Leaked account B session: $seenCookies');
    expect(res.error, isFalse);
    expect(res.data, isFalse);
    expect(
      seenCookies.any((e) => e.$1 == '/favorite' && (e.$2 ?? '').contains('session_a')),
      isTrue,
      reason: 'Expected account A session on /favorite, got: $seenCookies',
    );
  });

  test('3. NH restore refreshes logged state without manual re-init', () async {
    final received = <(String, String?)>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      await req.drain<void>();
      received.add((req.uri.path, req.headers.value(HttpHeaders.cookieHeader)));
      req.response
        ..headers.contentType = ContentType.html
        ..write('<html><body></body></html>');
      await req.response.close();
    });

    final nh = NhentaiNetwork();
    nh.baseUrl = 'http://127.0.0.1:${server.port}';
    final origin = Uri.parse(nh.baseUrl);

    // Logged-in state -> export backup.
    nhentai.data = {'account': 'ok'};
    await nhentai.saveData();
    jar.saveFromResponse(origin, [Cookie('sessionid', 'nh_sess_1')]);
    await nh.init();
    expect(nh.logged, isTrue);
    final loggedInBackup = '${root.path}/nh_in.picadata';
    await exportDataToFile(false, loggedInBackup);

    // Logout -> export logged-out backup.
    nhentai.data['account'] = null;
    await nhentai.saveData();
    nh.logout();
    expect(nh.logged, isFalse);
    final loggedOutBackup = '${root.path}/nh_out.picadata';
    await exportDataToFile(false, loggedOutBackup);

    // Restore logged-in backup WITHOUT manually calling nh.init().
    await importBackup(loggedInBackup, manual: true);
    expect(nhentai.isLogin, isTrue);
    expect(nh.logged, isTrue);

    final favRes = await nh.getFavorites(1);
    expect(favRes.error, isFalse, reason: favRes.errorMessage);
    expect(received, isNotEmpty);
    expect(received.first.$2, contains('sessionid=nh_sess_1'));

    // Now restore logged-out backup -> logged must turn false and cookies cleared.
    received.clear();
    await importBackup(loggedOutBackup, manual: true);
    expect(nhentai.isLogin, isFalse);
    expect(nh.logged, isFalse);
    final denied = await nh.getFavorites(1);
    expect(denied.error, isTrue);
    expect(received, isEmpty);
  });

  test('4. EHentai restore updates cached cookies/id/folders and clears on logout backup',
      () async {
    final ehUri = Uri.https('e-hentai.org', '/');
    ehentai.data = {
      'account': 'ok',
      'name': 'ehA',
      'favoriteNames': List.generate(10, (i) => 'FavA$i'),
    };
    await ehentai.saveData();
    jar.saveFromResponse(ehUri, [
      Cookie('ipb_member_id', '100')..domain = '.e-hentai.org',
      Cookie('ipb_pass_hash', 'hashA')..domain = '.e-hentai.org',
    ]);
    final backupA = '${root.path}/eh_a.picadata';
    await exportDataToFile(false, backupA);

    // Switch to account B and populate EhNetwork singleton cache.
    ehentai.data = {
      'account': 'ok',
      'name': 'ehB',
      'favoriteNames': List.generate(10, (i) => 'FavB$i'),
    };
    await ehentai.saveData();
    jar.deleteUri(ehUri);
    jar.saveFromResponse(ehUri, [
      Cookie('ipb_member_id', '200')..domain = '.e-hentai.org',
      Cookie('ipb_pass_hash', 'hashB')..domain = '.e-hentai.org',
    ]);
    EhNetwork.cache = null;
    expect(EhNetwork().id, '200');
    expect(EhNetwork().folderNames.first, 'FavB0');

    // Restore backup A -> EhNetwork cache must reflect A, not B.
    await importBackup(backupA, manual: true);
    expect(ehentai.isLogin, isTrue);
    expect(EhNetwork().id, '100');
    expect(EhNetwork().cookiesStr, contains('ipb_member_id=100'));
    expect(EhNetwork().cookiesStr, isNot(contains('200')));
    expect(EhNetwork().folderNames.first, 'FavA0');

    // Export & restore logged-out backup -> EhNetwork cache & cookies cleared.
    ehentai.data = {};
    await ehentai.saveData();
    EhNetwork().logout();
    final loggedOut = '${root.path}/eh_out.picadata';
    await exportDataToFile(false, loggedOut);

    await importBackup(backupA, manual: true);
    expect(EhNetwork().id, '100');
    await importBackup(loggedOut, manual: true);
    expect(ehentai.isLogin, isFalse);
    expect(EhNetwork().id, isEmpty);
    expect(EhNetwork().cookiesStr, isNot(contains('ipb_member_id')));
    expect(jar.loadForRequest(ehUri).where((c) => c.name == 'ipb_member_id'), isEmpty);
  });

  test('5. HTManga restore cancels in-flight login and synchronizes cookies',
      () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      await req.drain<void>();
      if (!started.isCompleted) started.complete();
      await release.future;
      req.response
        ..cookies.add(Cookie('ht_sid', 'late_b'))
        ..write(jsonEncode({'html': '登錄成功'}));
      await req.response.close();
    });

    final htOrigin = 'http://127.0.0.1:${server.port}';
    appdata.settings[31] = htOrigin;
    htManga.data = {'account': null};
    await htManga.saveData();
    final loggedOut = '${root.path}/ht_out.picadata';
    await exportDataToFile(false, loggedOut);

    // Account A backup.
    htManga.data = {'account': ['htA', 'pA'], 'name': 'htA'};
    await htManga.saveData();
    jar.saveFromResponse(Uri.parse(htOrigin), [Cookie('ht_sid', 'sess_a')]);
    final backupA = '${root.path}/ht_a.picadata';
    await exportDataToFile(false, backupA);

    // Switch to B and start slow relogin.
    htManga.data = {'account': ['htB', 'pB'], 'name': 'htB'};
    await htManga.saveData();
    jar.deleteUri(Uri.parse(htOrigin));
    jar.saveFromResponse(Uri.parse(htOrigin), [Cookie('ht_sid', 'sess_b')]);
    final pending = htManga.reLogin();
    await started.future;

    await IOOverrides.runWithIOOverrides(
      () => importBackup(loggedOut, manual: true),
      _SyncInterceptOverrides(onSourceReplaced: () {
        if (!release.isCompleted) release.complete();
      }),
    );

    expect(await pending, isFalse);
    expect(htManga.isLogin, isFalse);
    expect(jar.loadForRequest(Uri.parse(htOrigin)), isEmpty);

    // Restore A -> cookies and data restored to A.
    await importBackup(backupA, manual: true);
    expect(htManga.isLogin, isTrue);
    expect(htManga.data['name'], 'htA');
    expect(
      jar.loadForRequest(Uri.parse(htOrigin)).map((c) => '${c.name}=${c.value}'),
      contains('ht_sid=sess_a'),
    );
  });

  test('6. Custom JS source restore reloads runtime state and drops removed sources',
      () async {
    const script = '''
class ProbeSource extends ComicSource {
  name = "Probe";
  key = "probe_js";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  url = "https://example.invalid/probe.js";
  comic = {};
  account = {
    login: async (u, p) => { return "ok"; },
    logout: () => {},
  };
}
''';
    picacg.data = {'account': null};
    await picacg.saveData();
    final emptyBackup = '${root.path}/js_empty.picadata';
    await exportDataToFile(false, emptyBackup);

    File('${App.dataPath}/comic_source/probe_js.js').writeAsStringSync(script);
    File('${App.dataPath}/comic_source/probe_js.data')
        .writeAsStringSync(jsonEncode({'account': ['u1', 'p1'], 'marker': 'v1'}));
    await ComicSource.reload();
    expect(ComicSource.find('probe_js')?.isLogin, isTrue);
    JsEngine().runCode('ComicSource.sources.probe_js._memToken = "stale";');
    final withJsBackup = '${root.path}/js_with.picadata';
    await exportDataToFile(false, withJsBackup);

    // Restore backup without the custom source -> removed from Dart & JS.
    await importBackup(emptyBackup, manual: true);
    expect(ComicSource.find('probe_js'), isNull);
    expect(JsEngine().runCode('typeof ComicSource.sources.probe_js'), 'undefined');

    // Restore backup with the custom source -> freshly reloaded without stale JS property.
    await importBackup(withJsBackup, manual: true);
    expect(ComicSource.find('probe_js')?.isLogin, isTrue);
    expect(ComicSource.find('probe_js')?.data['marker'], 'v1');
    expect(
      JsEngine().runCode('typeof ComicSource.sources.probe_js._memToken'),
      'undefined',
    );
  });

  test('7. Failed import rolls back disk and all in-memory sessions consistently',
      () async {
    picacg.data = {'account': null};
    await picacg.saveData();
    final loggedOutBackup = '${root.path}/rollback_out.picadata';
    await exportDataToFile(false, loggedOutBackup);

    // Establish active logged-in sessions for all 5 built-in sources.
    final jmOrigin = Uri.parse('http://127.0.0.1:9999');
    final localJm = _LocalJm(jmOrigin.origin);
    JmNetwork.cache = localJm;
    jmNetwork = localJm;

    picacg.data = {
      'account': ['pB', 'pass'],
      'token': 'tok_b',
      'user': Profile('2', '', '', 0, 1, 'pB', '', false, '', '').toJson(),
    };
    await picacg.saveData();

    jm.data = {'account': ['jB', 'pass'], 'name': 'jB', 'id': 2};
    await jm.saveData();
    await localJm.cookieJar.saveFromResponse(jmOrigin, [Cookie('AVS', 'sess_b')]);

    final ehUri = Uri.https('e-hentai.org', '/');
    ehentai.data = {'account': 'ok', 'name': 'ehB'};
    await ehentai.saveData();
    jar.saveFromResponse(ehUri, [
      Cookie('ipb_member_id', '200')..domain = '.e-hentai.org',
      Cookie('ipb_pass_hash', 'hashB')..domain = '.e-hentai.org',
    ]);
    EhNetwork.cache = null;
    expect(EhNetwork().id, '200');

    final htUri = Uri.parse(appdata.settings[31]);
    htManga.data = {'account': ['hB', 'pass'], 'name': 'hB'};
    await htManga.saveData();
    jar.saveFromResponse(htUri, [Cookie('ht_sid', 'ht_b')]);

    final nh = NhentaiNetwork();
    nhentai.data = {'account': 'ok'};
    await nhentai.saveData();
    jar.saveFromResponse(Uri.parse(nh.baseUrl), [Cookie('sessionid', 'nh_b')]);
    await nh.init();
    expect(nh.logged, isTrue);

    // Trigger failure after comic_source and cookies.db were swapped.
    await expectLater(
      IOOverrides.runWithIOOverrides(
        () => importBackup(loggedOutBackup, manual: true),
        _SyncInterceptOverrides(failSettingsWrite: true),
      ),
      throwsA(isA<FileSystemException>()),
    );

    // Every source's disk + memory session must be cleanly back at B.
    expect(picacg.isLogin, isTrue);
    expect(PicacgNetwork().token, 'tok_b');
    expect(PicacgNetwork().user?.name, 'pB');

    expect(jm.isLogin, isTrue);
    expect(jm.data['name'], 'jB');
    final jmCookies = await jmNetwork.cookieJar.loadForRequest(jmOrigin);
    expect(jmCookies.map((c) => '${c.name}=${c.value}'), contains('AVS=sess_b'));

    expect(ehentai.isLogin, isTrue);
    expect(EhNetwork().id, '200');

    expect(htManga.isLogin, isTrue);
    expect(
      jar.loadForRequest(htUri).map((c) => '${c.name}=${c.value}'),
      contains('ht_sid=ht_b'),
    );

    expect(nhentai.isLogin, isTrue);
    expect(nh.logged, isTrue);
    expect(
      jar.loadForRequest(Uri.parse(nh.baseUrl)).map((c) => '${c.name}=${c.value}'),
      contains('sessionid=nh_b'),
    );
  });

  test('8. WebDAV downloadData restore refreshes NH and resets JM memory session',
      () async {
    resetSync();
    final dav = FakeWebdav();
    await dav.start();
    addTearDown(dav.stop);

    final nh = NhentaiNetwork();
    final nhServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => nhServer.close(force: true));
    var nhHits = 0;
    nhServer.listen((req) async {
      nhHits++;
      await req.drain<void>();
      req.response
        ..headers.contentType = ContentType.html
        ..write('<html><body></body></html>');
      await req.response.close();
    });
    nh.baseUrl = 'http://127.0.0.1:${nhServer.port}';

    final jmOrigin = Uri.parse('http://127.0.0.1:9998');
    final localJm = _LocalJm(jmOrigin.origin);
    JmNetwork.cache = localJm;
    jmNetwork = localJm;

    // Seed account A & NH logged-in, export and put on FakeWebdav.
    jm.data = {'account': ['jmA', 'pA'], 'name': 'jmA', 'id': 1};
    await jm.saveData();
    nhentai.data = {'account': 'ok'};
    await nhentai.saveData();
    jar.saveFromResponse(Uri.parse(nh.baseUrl), [Cookie('sessionid', 'dav_nh')]);
    await nh.init();

    final backupFile = '${root.path}/dav_a.picadata';
    await exportDataToFile(false, backupFile, version: 5);
    dav.files['/5.picadata'] = File(backupFile).readAsBytesSync();

    // Switch JM to B with active memory session, and log out NH.
    jm.data = {'account': ['jmB', 'pB'], 'name': 'jmB', 'id': 2};
    await jm.saveData();
    await localJm.cookieJar.saveFromResponse(jmOrigin, [Cookie('AVS', 'sess_b')]);
    nhentai.data = {};
    await nhentai.saveData();
    nh.logout();
    expect(nh.logged, isFalse);

    // Restore via Webdav.downloadData(config).
    expect(await Webdav.downloadData(dav.config), isTrue);

    expect(jm.data['name'], 'jmA');
    expect(await localJm.cookieJar.loadForRequest(jmOrigin), isEmpty);
    expect(nhentai.isLogin, isTrue);
    expect(nh.logged, isTrue);
    final res = await nh.getFavorites(1);
    expect(res.error, isFalse);
    expect(nhHits, 1);
  });
}
