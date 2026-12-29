import 'dart:io';

import 'package:cookie_jar/cookie_jar.dart' show FileStorage, PersistCookieJar;
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/init.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_harness.dart';

void main() {
  late SingleInstanceCookieJar active;
  late Database db;
  final testHost = Uri.https('books.example.invalid', '/page/7');
  const locations = ['cookies', 'eh_cookies', 'comic_source/cookies'];

  Directory directory(String name) => Directory('${App.dataPath}/$name');

  Future<void> put(String name, Uri site, {bool shared = false}) async {
    final legacy = PersistCookieJar(storage: FileStorage(directory(name).path));
    await legacy.saveFromResponse(site, [
      Cookie('probe', site.host)
        ..domain = shared ? '.${site.host}' : null
        ..path = site.path
        ..secure = true
        ..httpOnly = true
        ..maxAge = 86400
    ]);
  }

  setUpAll(() async {
    await initTestApp();
    active = SingleInstanceCookieJar('${App.dataPath}/sessions.db');
    db = sqlite3.open(active.path);
  });
  tearDown(() {
    db.execute('DROP TRIGGER IF EXISTS inject');
    active.deleteAll();
    for (final name in locations) {
      final temp = directory(name);
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    }
  });
  tearDownAll(() {
    db.dispose();
    active.dispose();
    SingleInstanceCookieJar.instance = null;
  });

  test('a lone NH legacy folder is migrated and read back before cleanup',
      () async {
    final site = Uri.https('nhentai.net', '/');
    await put('cookies', site);
    await checkOldData();
    expect(active.loadForRequest(site).length, 1);
    expect(directory('cookies').existsSync(), isFalse);
  });

  test('host and shared records keep their paths, flags and expiration',
      () async {
    final first = Uri.https('e-hentai.org', '/');
    final second = Uri.https('exhentai.org', '/sub');
    await put('eh_cookies', first, shared: true);
    await put('eh_cookies', second);
    await put('comic_source/cookies', testHost);
    await checkOldData();
    for (final site in [first, second, testHost]) {
      final matches = active.loadForRequest(site);
      expect(matches.length, 1);
      final item = matches.single;
      expect(item.value == site.host, isTrue);
      expect(item.path, site.path);
      expect(item.secure && item.httpOnly, isTrue);
      expect(item.expires?.isAfter(DateTime.now()), isTrue);
    }
    expect(directory('eh_cookies').existsSync(), isFalse);
    expect(directory('comic_source/cookies').existsSync(), isFalse);
  });

  for (final fault in ['write', 'readback']) {
    test('a $fault failure retains the old files and retries safely', () async {
      final name = locations.last;
      await put(name, testHost);
      db.execute(fault == 'write'
          ? "CREATE TRIGGER inject BEFORE INSERT ON cookies "
              "BEGIN SELECT RAISE(ABORT,'busy'); END"
          : "CREATE TRIGGER inject AFTER INSERT ON cookies "
              "BEGIN UPDATE cookies SET secure = 0; END");
      await checkOldData();
      expect(directory(name).existsSync(), isTrue);
      expect(active.loadForRequest(testHost).length, 0);
      db.execute('DROP TRIGGER inject');
      await checkOldData();
      expect(active.loadForRequest(testHost).length, 1);
      expect(directory(name).existsSync(), isFalse);
    });
  }

  for (final name in locations) {
    test('a conflicting NH session cannot return after logout ($name)', () async {
      final site = Uri.parse(NhentaiNetwork().baseUrl).replace(path: '/');
      final legacy = PersistCookieJar(storage: FileStorage(directory(name).path));
      await legacy.saveFromResponse(site, [
        Cookie('sessionid', 'old')..path = '/',
      ]);
      active.saveFromResponse(site, [Cookie('sessionid', 'new')..path = '/']);
      await checkOldData();
      expect(active.loadForRequest(site).single.value == 'new', isTrue);
      expect(NhentaiNetwork().logged, isTrue);

      active.deleteAll();
      nhentai.data.remove('account');
      await nhentai.saveData();
      await checkOldData();
      await nhentai.loadData();
      expect(active.loadForRequest(site).length, 0);
      expect(NhentaiNetwork().logged, isFalse);
      expect(nhentai.isLogin, isFalse);
      expect(directory(name).listSync(recursive: true).whereType<File>()
          .any((f) => f.uri.pathSegments.last == site.host), isTrue);
    });
  }

  test('a newer session is not replaced by a conflicting old record', () async {
    await put(locations.last, testHost);
    active.saveFromResponse(testHost,
        [Cookie('probe', 'newer')..path = testHost.path]);
    await checkOldData();
    expect(directory(locations.last).existsSync(), isTrue);
    expect(active.loadForRequest(testHost).single.value == 'newer', isTrue);
  });

  test('a legacy domain variant cannot shadow a live host-only record',
      () async {
    await put(locations.last, testHost, shared: true);
    active.saveFromResponse(testHost,
        [Cookie('probe', 'newer')..path = testHost.path]);
    await checkOldData();
    expect(active.loadForRequest(testHost).length, 1);
    expect(directory(locations.last).existsSync(), isTrue);
  });

  test('a malformed index or unknown files are not discarded', () async {
    final name = locations.last;
    await put(name, testHost);
    final file = directory(name).listSync(recursive: true)
        .whereType<File>()
        .singleWhere((file) => file.uri.pathSegments.last == '.index');
    file.writeAsStringSync('{');
    await checkOldData();
    expect(file.existsSync(), isTrue);
    expect(active.loadForRequest(testHost).length, 0);
  });
}
