import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/network/cookie_jar.dart';

import '../fake_webdav.dart';

void main() {
  late Directory root;
  late HttpServer server;
  late HttpOverrides? previous;
  final methods = <String>[];

  setUpAll(() async {
    root = await initTestApp();
    previous = HttpOverrides.current;
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    SingleInstanceCookieJar('${App.dataPath}/cookies.db');
    await JsEngine().init();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await request.drain<void>();
      methods.add(request.method);
      request.response.write('image');
      await request.response.close();
    });

    final source = await ComicSourceParser().parse('''
class CopiedNetwork extends ComicSource {
  name = "copy";
  key = "copy";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  comic = {
    loadEp: async (id, mode) => {
      const url = "http://127.0.0.1:${server.port}/page";
      const {get, post, put, patch, delete: del} = Network;
      const api = mode === "spread" ? {...Network} :
                  mode === "assign" ? Object.assign({}, Network) :
                  {get, post, put, patch, delete: del};
      const images = [];
      for (const method of ["get", "post", "put", "patch", "delete"]) {
        const call = api[method];
        const response = mode === "destructure" ? await call(url, {}) :
                                                 await api[method](url, {});
        images.push(response.body);
      }
      return {images};
    }
  };
}
''', 'copy.js');
    ComicSource.sources = [source];
  });

  tearDownAll(() async {
    await server.close(force: true);
    HttpOverrides.global = previous;
    ComicSource.sources.clear();
    JsEngine().dispose();
    SingleInstanceCookieJar.instance!.dispose();
    SingleInstanceCookieJar.instance = null;
    root.deleteSync(recursive: true);
  });

  for (final mode in ['spread', 'destructure', 'assign']) {
    test('scoped Network supports $mode when loading a chapter', () async {
      methods.clear();
      final result =
          await ComicSource.find('copy')!.loadComicPages!('book', mode);
      expect(result.error, isFalse, reason: result.errorMessage);
      expect(result.data, List.filled(5, 'image'));
      expect(methods, ['GET', 'POST', 'PUT', 'PATCH', 'DELETE']);
    });
  }
}
