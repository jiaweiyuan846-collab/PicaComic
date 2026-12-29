import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/res.dart';

import '../fake_webdav.dart';

class _FavoriteResponse extends EhNetwork {
  _FavoriteResponse(this.body) : super.create();

  final String body;

  @override
  Future<Res<String>> post(String url, dynamic data,
          {Map<String, String>? headers}) async =>
      Res(body);
}

void main() {
  setUpAll(() async {
    final root = await initTestApp();
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    final jar = SingleInstanceCookieJar(':memory:');
    addTearDown(() {
      jar.dispose();
      root.deleteSync(recursive: true);
    });
  });

  test('EH rejects a login form in a successful HTTP response', () async {
    for (final body in [
      '<form action="/bounce_login.php"><input name="user"></form>',
      '<form><input type="password"></form>',
      '<html><body>ok</body></html>',
    ]) {
      final client = _FavoriteResponse(body);
      final ok = body.startsWith('<html>');
      expect(await client.favorite('1', 'sample'), ok);
      expect(await client.unfavorite('1', 'sample'), ok);
      expect(await client.unfavorite2('1'), ok);
    }
  });

  test('HT rejects an explicit refusal even with HTTP 200', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    appdata.settings[31] = 'http://127.0.0.1:${server.port}';
    var reply = '';
    server.listen((request) async {
      await request.drain<void>();
      request.response.write(reply);
      await request.response.close();
    });
    final client = HtmangaNetwork();
    for (final body in ['{"html":"denied"}', '{"success":false}', 'ok']) {
      reply = body;
      final ok = body == 'ok';
      expect(await client.deleteFolder('1'), ok);
      expect((await client.delFavorite('1')).success, ok);
    }
  });
}
