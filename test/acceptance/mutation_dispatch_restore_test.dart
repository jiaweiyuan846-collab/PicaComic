import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';

import '../fake_webdav.dart';

void main() {
  test('restore after a favorite tap but before HTTP dispatch cancels the write',
      () async {
    final root = await initTestApp();
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    final jar = SingleInstanceCookieJar('${App.dataPath}/cookies.db');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      HttpOverrides.global = previous;
      await server.close(force: true);
      jar.dispose();
      SingleInstanceCookieJar.instance = null;
      root.deleteSync(recursive: true);
    });
    int hits = 0;
    server.listen((request) async {
      await request.drain<void>();
      hits++;
      request.response.write('{"favorite":true}');
      await request.response.close();
    });
    final client = NhentaiNetwork()..baseUrl = 'http://127.0.0.1:${server.port}';
    await client.init();
    final started = Completer<void>();
    final release = Completer<void>();
    client.dio.interceptors.insert(0, InterceptorsWrapper(
      onRequest: (options, handler) async {
        if (!started.isCompleted) started.complete();
        await release.future;
        handler.next(options);
      },
    ));
    final pending = client.favoriteComic('1', 'old');
    await started.future;
    await SessionGate.runRestore(() async {});
    release.complete();
    final result = await pending;
    expect(hits, 0);
    expect(result.error, isTrue);
    expect((await client.favoriteComic('1', 'new')).success, isTrue);
    expect(hits, 1);
  });
}
