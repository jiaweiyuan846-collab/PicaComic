import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ht_manga.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/network/res.dart';

import '../fake_webdav.dart';

class _Pica extends Fake implements PicacgNetwork {
  @override
  Future<Res<String>> login(String email, String password) async =>
      const Res('candidate');

  @override
  Future<Res<Profile>> getProfile([bool log = true, String? candidate]) async =>
      const Res.error('profile offline');
}

class _DelayedProfile extends _Pica {
  final started = Completer<void>();
  final reply = Completer<Res<Profile>>();
  @override
  Profile? user;

  @override
  Future<Res<Profile>> getProfile([bool log = true, String? candidate]) {
    started.complete();
    return reply.future;
  }
}

class _Jm extends JmNetwork {
  _Jm() : super.create();

  @override
  Future<Res<dynamic>> post(String url, String data) async =>
      const Res.error('offline');

  int updates = 0;

  @override
  Future<void> updateImgUrl(int index) async {
    updates++;
  }
}

void main() {
  late Directory root;
  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
    SingleInstanceCookieJar(':memory:');
    ComicSource.sources = [picacg, jm, htManga];
  });
  tearDownAll(() {
    SingleInstanceCookieJar.instance?.dispose();
    root.deleteSync(recursive: true);
  });
  setUp(() {
    picacg.data = {};
    jm.data = {};
    htManga.data = {};
    appdata.settings[15] = '0';
    appdata.settings[58] = '0';
    appdata.settings[17] = '0';
    appdata.settings[88] = '0';
  });

  test('failed profile validation preserves the previous login and error',
      () async {
    PicacgNetwork.cache = _Pica();
    addTearDown(() => PicacgNetwork.cache = null);
    final prior = ['before', 'input'];
    final details = {'name': 'before'};
    picacg.data['account'] = prior;
    picacg.data['user'] = details;
    picacg.data['token'] = 'previous';
    final result = await picacg.account!.login!('sample', 'input');
    expect(picacg.data['token'] == 'previous', isTrue);
    expect(identical(picacg.data['account'], prior), isTrue);
    expect(identical(picacg.data['user'], details), isTrue);
    expect(result.errorMessage, 'profile offline');
  });

  test('failed JM login leaves the saved account intact and stops', () async {
    final prior = jmNetwork;
    final client = _Jm();
    jmNetwork = client;
    addTearDown(() => jmNetwork = prior);
    final previous = ['sample', 'original'];
    jm.data['account'] = previous;
    await jm.saveData();
    final result = await jm.account!.login!('sample', 'input');
    expect(result.error, isTrue);
    expect(identical(jm.data['account'], previous), isTrue);
    await jm.loadData();
    expect(jm.data['account'] == null, isFalse);
    expect(jm.data['account'].last == previous.last, isTrue);
    expect(client.updates, 0);
  });

  test('failed HT login cannot mark an anonymous user as logged in', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    appdata.settings[31] = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      await request.drain<void>();
      request.response.write('{"html":"denied"}');
      await request.response.close();
    });
    final result = await htManga.account!.login!('sample', 'input');
    expect(result.error, isTrue);
    expect(htManga.isLogin, isFalse);
  });

  test('concurrent HT renewals share the same response', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    appdata.settings[31] = 'http://127.0.0.1:${server.port}';
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      request.response.write('{"html":"登錄成功"}');
      await request.response.close();
    });
    htManga.data = {'account': ['sample', 'input']};
    expect(await Future.wait([htManga.reLogin(), htManga.reLogin()]), [true, true]);
    expect(calls, 1);
  });

  for (final replace in [false, true]) {
    test('HT ignores delayed sign-in after account changes (replace=$replace)',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = Uri.parse('http://127.0.0.1:${server.port}');
      appdata.settings[31] = origin.origin;
      final jar = SingleInstanceCookieJar.instance!..deleteAll();
      final started = Completer<void>();
      final release = Completer<void>();
      server.listen((request) async {
        await request.drain<void>();
        started.complete();
        await release.future;
        request.response.cookies.add(Cookie('test', 'late'));
        request.response.write('{"html":"登錄成功"}');
        await request.response.close();
      });
      htManga.data = {'name': 'before', 'account': ['before', 'input']};
      await htManga.saveData();
      final pending = htManga.reLogin();
      await started.future;
      if (replace) {
        htManga.data = {'name': 'other', 'account': ['other', 'input']};
        jar.saveFromResponse(origin, [Cookie('test', 'other')]);
      } else {
        htManga.data['account'] = null;
        htManga.account!.logout();
      }
      await htManga.saveData();
      release.complete();
      final accepted = await pending;
      final expected = replace ? 'other' : null;
      final memory = htManga.data['name'];
      await htManga.loadData();
      expect([memory, htManga.data['name']], [expected, expected]);
      expect(htManga.isLogin, replace);
      expect(jar.loadForRequest(origin).firstOrNull?.value == expected, isTrue);
      expect(accepted, isFalse);
    });
  }

  test('missing or invalid stored account cannot start re-login', () async {
    for (final value in ['ok', [], ['sample'], ['sample', null]]) {
      final source = ComicSource.named(
        name: 'fake',
        key: 'fake',
        filePath: 'test',
        account: AccountConfig.named(
          logout: () {},
          login: (name, input) async => const Res(true),
        ),
      );
      source.data['account'] = value;
      expect(await source.reLogin(), isFalse);
    }
  });

  test('reloading after source data disappears clears the old session', () async {
    final source = ComicSource.named(name: 'fake', key: 'fake', filePath: 'test');
    source.data['account'] = 'ok';
    await source.loadData();
    expect(source.isLogin, isFalse);
  });

  test('a late Pica profile cannot reverse logout during automatic sign-in',
      () async {
    final client = _DelayedProfile();
    PicacgNetwork.cache = client;
    addTearDown(() => PicacgNetwork.cache = null);
    picacg.data['account'] = ['before', 'input'];
    final pending = picacg.reLogin();
    await client.started.future;
    picacg.data['account'] = null;
    picacg.account!.logout();
    client.reply.complete(Res(Profile(
        '1', '', '', 1, 1, 'before', '', null, null, null)));
    expect(await pending, isFalse);
    expect(picacg.isLogin, isFalse);
    expect(picacg.data['user'] == null && client.user == null, isTrue);
  });

  test('cached Pica user tracks a restored account instead of the previous one',
      () {
    PicacgNetwork.cache = null;
    addTearDown(() => PicacgNetwork.cache = null);
    Map<String, dynamic> restored(String id) => {
          'account': [id, 'input'],
          'token': id,
          'user': Profile(id, '', '', 1, 1, id, '', null, null, null).toJson(),
        };
    picacg.data = restored('one');
    expect(network.user?.name == 'one', isTrue);
    picacg.data = restored('two');
    expect(network.user?.name == 'two', isTrue);
  });
}
