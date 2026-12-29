import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/cache_network.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';

import '../fake_webdav.dart';

class _Local extends JmNetwork {
  _Local(this.baseUrl) : super.create();

  @override
  final String baseUrl;
}

class _Confirmed extends _Local {
  _Confirmed(super.baseUrl);

  @override
  Future<Res<dynamic>> post(String url, String data) async {
    await cookieJar.saveFromResponse(Uri.parse(baseUrl), [Cookie('test', 'new')]);
    return const Res({'username': 'sample', 'uid': 2});
  }

  @override
  Future<Res<dynamic>> get(String url,
          {Map<String, String>? header,
          CacheExpiredTime expiredTime = CacheExpiredTime.long,
          bool isRetry = false}) async =>
      const Res({'img_host': 'cdn.example.invalid'});
}

void main() {
  late HttpServer server;
  late _Local client;
  setUpAll(() async {
    final root = await initTestApp();
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[15] = '0';
    appdata.settings[45] = '';
    appdata.settings[58] = '0';
    appdata.settings[88] = '0';
    addTearDown(() => root.deleteSync(recursive: true));
  });
  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    client = _Local('http://127.0.0.1:${server.port}');
  });

  for (final read in [true, false]) {
    test('JM parse errors exclude response text from logs (read=$read)', () async {
      const marker = 'response-marker';
      server.listen((request) async {
        await request.drain<void>();
        request.response.write('$marker{');
        await request.response.close();
      });
      LogManager.clear();
      var printed = false;
      final result = await runZoned(
          () => read
              ? client.get('${client.baseUrl}/read')
              : client.post('${client.baseUrl}/login', ''),
          zoneSpecification: ZoneSpecification(print: (_, parent, zone, line) {
        if (line.contains(marker)) printed = true;
      }));
      expect(result.error, isTrue);
      expect(LogManager.logs.any((e) => e.content.contains(marker)), isFalse);
      expect(printed, isFalse);
      expect(result.errorMessage!.contains(marker), isFalse);
    });
  }

  test('JM rejection cannot replace the active in-memory session', () async {
    final origin = Uri.parse(client.baseUrl);
    await client.cookieJar.saveFromResponse(origin, [Cookie('test', 'old')]);
    server.listen((request) async {
      await request.drain<void>();
      request.response
        ..statusCode = 401
        ..cookies.add(Cookie('test', 'other'))
        ..write('{"errorMsg":"denied"}');
      await request.response.close();
    });
    expect((await client.login('sample', 'input')).error, isTrue);
    final retained = await client.cookieJar.loadForRequest(origin);
    expect(retained.length == 1 && retained.single.value == 'old', isTrue);
  });

  for (final settings in [true, false]) {
    test('JM preserves both files when storage fails (settings=$settings)',
        () async {
      final previous = jmNetwork;
      addTearDown(() => jmNetwork = previous);
      jmNetwork = _Confirmed(client.baseUrl);
      final origin = Uri.parse(client.baseUrl);
      await jmNetwork.cookieJar.saveFromResponse(origin, [Cookie('test', 'old')]);
      ComicSource.sources = [jm];
      jm.data = {'name': 'before', 'id': 1, 'account': ['before', 'input']};
      appdata.settings[37] = '0';
      appdata.settings[86] = 'previous.invalid';
      await jm.saveData();
      await appdata.updateSettings(false);
      final file = File('${App.dataPath}/settings');
      final before = file.readAsBytesSync();
      final target = settings ? 'settings' : 'comic_source/jm.data';
      final block = Directory('${App.dataPath}/$target.tmp')..createSync();
      addTearDown(() {
        if (block.existsSync()) block.deleteSync();
      });
      final login = jm.account!.login!;
      expect((await login('sample', 'input')).error, isTrue);
      expect(jm.data['name'] == 'before', isTrue);
      await jm.loadData();
      expect(jm.data['account'].first == 'before', isTrue);
      expect(appdata.settings[86] == 'previous.invalid', isTrue);
      expect(listEquals(before, file.readAsBytesSync()), isTrue);
      final saved = await jmNetwork.cookieJar.loadForRequest(origin);
      expect(saved.length == 1 && saved.first.value == 'old', isTrue);
      block.deleteSync();
      expect((await login('sample', 'input')).data, isTrue);
      await jm.loadData();
      expect(jm.data['name'] == 'sample', isTrue);
      expect(appdata.settings[86] == 'cdn.example.invalid', isTrue);
      expect((await jmNetwork.cookieJar.loadForRequest(origin))
          .single.value == 'new', isTrue);
    });
  }
}
