import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';

import '../fake_webdav.dart';

void main() {
  late HttpServer server;
  late NhentaiNetwork client;

  setUpAll(() async {
    final root = await initTestApp();
    HttpOverrides.global = null;
    final jar = SingleInstanceCookieJar(':memory:');
    addTearDown(() {
      jar.dispose();
      root.deleteSync(recursive: true);
    });
  });
  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    client = NhentaiNetwork()..baseUrl = 'http://127.0.0.1:${server.port}';
    await client.init();
  });
  tearDown(() async {
    client.dio.close(force: true);
    await server.close(force: true);
  });

  test('relative redirects preserve the path and updated query', () async {
    server.listen((request) async {
      if (request.uri.path.endsWith('/start')) {
        request.response
          ..statusCode = 302
          ..headers.set('location', 'next?p=2');
      } else {
        request.response.write(request.uri.toString());
      }
      await request.response.close();
    });
    final result = await client.get('${client.baseUrl}/books/start');
    expect(result.data, '/books/next?p=2');
  });

  test('stop on a redirect loop instead of following indefinitely', () async {
    var count = 0;
    server.listen((request) async {
      if (++count < 9) {
        request.response
          ..statusCode = 302
          ..headers.set('location', '/repeat');
      } else {
        request.response.write('stop');
      }
      await request.response.close();
    });
    final result = await client.get('${client.baseUrl}/repeat');
    expect(result.error, isTrue);
    expect(count, lessThan(9));
  });

  test('search pagination reads only the page value, never query digits',
      () async {
    server.listen((request) async {
      request.response.write('''
        <div class="gallery" data-tags="16346">
          <a href="/g/1/"><img src="example"></a>
          <div class="caption">Title</div>
        </div>
        <section class="pagination">
          <a class="last" href="?q=123&amp;page=5">Last</a>
        </section>''');
      await request.response.close();
    });
    final result = await client.search('123', 1);
    expect(result.subData, 5);
    expect(result.data.single.lang, 'Unknown');
  });

  for (final add in [false, true]) {
    test('NH favorite rejects login redirects and unconfirmed data ($add)',
        () async {
      var step = 0;
      server.listen((request) async {
        await request.drain<void>();
        if (step == 0) {
          request.response
            ..statusCode = 302
            ..headers.set('location', '/login/');
        } else {
          request.response.write(step == 1 ? '{}' : '{"favorite":$add}');
        }
        await request.response.close();
      });
      for (; step <= 2; step++) {
        final result = await (add
            ? client.favoriteComic('1', 'sample')
            : client.unfavoriteComic('1', 'sample'));
        expect(result.error, step != 2);
      }
    });
  }

  test('NH does not restore a blank session as a signed-in account', () async {
    final uri = Uri.parse(client.baseUrl);
    client.cookieJar!.saveFromResponse(uri, [Cookie('sessionid', '')]);
    client.dio.close(force: true);
    await client.init();
    expect(client.logged, isFalse);
    client.logout();
  });
}
