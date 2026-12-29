import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';

import '../fake_webdav.dart';

class _Local extends JmNetwork {
  _Local(this.baseUrl) : super.create();

  @override
  final String baseUrl;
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
}
