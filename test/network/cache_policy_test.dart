import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/network/cache_network.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';

import '../fake_webdav.dart';

class _Cache extends Fake implements CacheManager {
  _Cache(this.file);

  final File file;

  @override
  Future<void> writeCache(String key, Uint8List data, [int duration = 0]) async {
    file.writeAsBytesSync(data);
  }

  @override
  Future<String?> findCache(String key) async => file.existsSync() ? file.path : null;
}

void main() {
  late Directory root;
  late HttpServer server;
  late String url;
  late File file;

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    addTearDown(() => root.deleteSync(recursive: true));
  });
  setUp(() async {
    file = File('${root.path}/response');
    CacheManager.instance = _Cache(file);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = 'http://127.0.0.1:${server.port}/test';
    addTearDown(() async {
      await server.close(force: true);
      CacheManager.instance = null;
      if (file.existsSync()) file.deleteSync();
    });
  });

  test('a rejected response cannot become a cached success on retry', () async {
    int hits = 0;
    server.listen((request) async {
      final first = ++hits == 1;
      request.response.statusCode = first ? 401 : 200;
      request.response.write(first ? 'rejected' : 'fresh');
      await request.response.close();
    });
    final options = BaseOptions(validateStatus: (_) => true);
    expect((await CachedNetwork().get(url, options)).statusCode, 401);
    expect((await CachedNetwork().get(url, options)).data, 'fresh');
    expect((await CachedNetwork().get(url, options)).data, 'fresh');
    expect(hits, 2);
  });

  test('JM account checks ignore stale cached results', () async {
    file.writeAsStringSync('{"cached":true}');
    server.listen((request) async {
      request.response.statusCode = 401;
      request.response.write('{"errorMsg":"rejected"}');
      await request.response.close();
    });
    final result = await JmNetwork.create().get(url, expiredTime: CacheExpiredTime.no);
    expect(result.errorMessage, 'rejected');
  });
}
