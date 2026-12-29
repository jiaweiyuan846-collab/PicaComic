import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ht_manga.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';

import '../fake_webdav.dart';

class _Offline extends Fake implements HttpClient {
  int calls = 0;

  @override
  Duration? connectionTimeout;

  @override
  set idleTimeout(Duration value) {}

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    calls++;
    throw const SocketException('offline');
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  setUpAll(() async {
    final root = await initTestApp();
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    addTearDown(() => root.deleteSync(recursive: true));
  });
  setUp(() {
    final jar = SingleInstanceCookieJar(':memory:');
    addTearDown(() {
      jar.dispose();
      SingleInstanceCookieJar.instance = null;
    });
  });

  test('HT reloads the destination session on same-origin redirects', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = Uri.parse('http://127.0.0.1:${server.port}/');
    appdata.settings[31] = origin.origin;
    final jar = SingleInstanceCookieJar.instance!;
    jar.saveFromResponse(origin, [
      Cookie('sample', 'start')..path = '/start',
      Cookie('sample', 'protected')..path = '/private',
    ]);
    server.listen((request) async {
      await request.drain<void>();
      if (request.uri.path == '/start') {
        request.response
          ..statusCode = 302
          ..headers.set('location', '/private/book')
          ..cookies.add(Cookie('fresh', 'yes')..path = '/private');
      } else {
        final fields = request.cookies.map((c) => c.value).toSet();
        if (fields.length != 2 || !fields.containsAll(['protected', 'yes'])) {
          request.response.statusCode = 403;
        }
        request.response.write('ok');
      }
      await request.response.close();
    });
    final result = await HtmangaNetwork().get('${origin}start', cache: false);
    expect(result.dataOrNull, 'ok');
  });

  test('HT commits replacement session only after confirmed login', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = Uri.parse('http://127.0.0.1:${server.port}/');
    appdata.settings[31] = origin.origin;
    final jar = SingleInstanceCookieJar.instance!;
    jar.saveFromResponse(origin, [Cookie('test', 'original')]);
    final prior = ['before', 'input'];
    htManga.data = {'name': 'before', 'account': prior};
    await htManga.saveData();
    var allow = false;
    server.listen((request) async {
      await request.drain<void>();
      request.response.headers.contentType = ContentType.text;
      request.response.cookies.add(Cookie('test', 'new'));
      request.response.write(allow ? '{"html":"登錄成功"}' : '{"html":"denied"}');
      await request.response.close();
    });
    final rejected = await HtmangaNetwork().login('sample', 'input');
    expect(rejected.error, isTrue);
    expect(jar.loadForRequest(origin).single.value == 'original', isTrue);
    expect(identical(htManga.data['account'], prior), isTrue);
    allow = true;
    final block = Directory('${App.dataPath}/comic_source/htmanga.data.tmp')
      ..createSync();
    expect((await HtmangaNetwork().login('sample', 'input')).error, isTrue);
    expect(jar.loadForRequest(origin).single.value == 'original', isTrue);
    expect(identical(htManga.data['account'], prior), isTrue);
    block.deleteSync();
    expect((await HtmangaNetwork().login('sample', 'input')).data, isTrue);
    expect(jar.loadForRequest(origin).single.value == 'new', isTrue);
    await htManga.loadData();
    expect(htManga.data['name'] == 'sample', isTrue);
  });

  for (final folder in [false, true]) {
    test('HT delete is not retried after a connection error (folder=$folder)',
        () async {
      final offline = _Offline();
      appdata.settings[31] = 'https://example.invalid';
      await HttpOverrides.runZoned(() async {
        if (folder) {
          expect(await HtmangaNetwork().deleteFolder('1'), isFalse);
        } else {
          expect((await HtmangaNetwork().delFavorite('1')).error, isTrue);
        }
      }, createHttpClient: (_) => offline);
      expect(offline.calls, 1);
    });
  }
}
