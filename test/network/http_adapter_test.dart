import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/cookie_jar.dart';

import '../fake_webdav.dart';

class _Transport implements HttpClientAdapter {
  _Transport(this.reply);

  final ResponseBody Function(RequestOptions) reply;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options.copyWith());
    return reply(options);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  setUp(() {
    appdata.settings[58] = '0';
    LogManager.clear();
  });

  test('request, response and error logs omit private data', () async {
    const marker = 'sample-private-field';
    final dio = logDio();
    addTearDown(() => dio.close(force: true));
    (dio.httpClientAdapter as AppHttpAdapter).adapter = _Transport((options) {
      return ResponseBody.fromString(marker, options.method == 'GET' ? 400 : 200,
          headers: {
            'x-private': [marker]
          });
    });
    await runZoned(() async {
      await dio.post('https://example.invalid/$marker',
          data: marker, options: Options(headers: {'x-private': marker}));
      await expectLater(dio.get('https://example.invalid/?q=$marker'),
          throwsA(isA<DioException>()));
    }, zoneSpecification: ZoneSpecification(print: (_, __, ___, ____) {}));
    expect(LogManager.logs, isNotEmpty);
    expect(LogManager.logs.any((entry) => entry.content.contains(marker)), false);
    expect(LogManager.logs.any((entry) => entry.content.contains('400')), true);
  });

  for (final method in ['POST', 'GET']) {
    test('do not retry ${method == "POST" ? "writes" : "cancellations"}', () async {
      final transport = _Transport((options) {
        throw DioException(
            requestOptions: options,
            type: method == 'POST'
                ? DioExceptionType.receiveTimeout
                : DioExceptionType.cancel);
      });
      final adapter = AppHttpAdapter(false)..adapter = transport;
      await expectLater(
          adapter.fetch(RequestOptions(method: method, path: '/'), null, null),
          throwsA(isA<DioException>()));
      expect(transport.requests, hasLength(1));
    });
  }

  test('transient safe read can still be retried', () async {
    var first = true;
    final transport = _Transport((options) {
      if (first) {
        first = false;
        throw DioException.connectionTimeout(
            timeout: const Duration(seconds: 1), requestOptions: options);
      }
      return ResponseBody.fromString('ok', 200);
    });
    final adapter = AppHttpAdapter(false)..adapter = transport;
    expect((await adapter.fetch(RequestOptions(path: '/'), null, null)).statusCode,
        200);
    expect(transport.requests, hasLength(2));
  });

  group('mapped requests', () {
    setUpAll(() async {
      final root = await initTestApp();
      addTearDown(() => root.deleteSync(recursive: true));
      File('${root.path}/rule.json').writeAsStringSync(jsonEncode({
        'sni': ['example.invalid'],
        'rule': {'example.invalid': '192.0.2.1'}
      }));
    });
    setUp(() => appdata.settings[58] = '1');

    RequestOptions request({bool follow = true}) => RequestOptions(
        path: 'http://example.invalid/books/start?q=1',
        followRedirects: follow,
        maxRedirects: 2,
        headers: {'x-private': 'marker'});

    test('relative redirect keeps the original host and resolves the query',
        () async {
      var first = true;
      final transport = _Transport((options) {
        if (first) {
          first = false;
          return ResponseBody.fromString('', 302, headers: {
            'location': ['next?p=2']
          });
        }
        return ResponseBody.fromString('ok', 200);
      });
      final adapter = AppHttpAdapter(false)..adapter = transport;
      await adapter.fetch(request(), null, null);
      expect(transport.requests.first.headers['host'], 'example.invalid');
      expect(transport.requests.last.uri.toString(),
          'http://192.0.2.1/books/next?p=2');
    });

    test('honor redirect opt-out and do not forward private headers', () async {
      final transport = _Transport((options) {
        if (options.uri.host == '192.0.2.1') {
          return ResponseBody.fromString('', 302, headers: {
            'location': ['https://other.invalid/end']
          });
        }
        return ResponseBody.fromString('ok', 200);
      });
      final adapter = AppHttpAdapter(false)..adapter = transport;
      final res = await adapter.fetch(request(follow: false), null, null);
      expect(res.statusCode, 302);
      expect(transport.requests, hasLength(1));
      await adapter.fetch(request(), null, null);
      expect(transport.requests.last.headers.containsKey('x-private'), false);
      expect(transport.requests.last.headers['host'], isNot('example.invalid'));
    });

    test('redirect limit terminates a loop without restarting it', () async {
      var calls = 0;
      final transport = _Transport((options) {
        if (++calls > 4) return ResponseBody.fromString('stop', 200);
        return ResponseBody.fromString('', 302, headers: {
          'location': ['/again']
        });
      });
      final adapter = AppHttpAdapter(false)..adapter = transport;
      await expectLater(adapter.fetch(request(), null, null),
          throwsA(isA<DioException>()));
      expect(calls, 3);
    });
  });

  test('default transport drops private headers across a port redirect',
      () async {
    final first = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await first.close(force: true);
      await other.close(force: true);
    });
    final jar = CookieJarSql(':memory:');
    addTearDown(jar.dispose);
    jar.saveFromResponse(Uri.parse('http://127.0.0.1:${first.port}/'),
        [Cookie('sample', 'session')]);
    final seen = <bool>[];
    final hasSession = <bool>[];
    first.listen((request) async {
      hasSession.add(request.cookies.isNotEmpty);
      seen.add(request.headers.value('x-private') != null);
      request.response
        ..statusCode = 302
        ..headers.set('location', 'http://127.0.0.1:${other.port}/end?p=3');
      await request.response.close();
    });
    other.listen((request) async {
      hasSession.add(request.cookies.isNotEmpty);
      seen.add(request.headers.value('x-private') != null);
      request.response.write(request.uri.query);
      await request.response.close();
    });
    final dio = logDio();
    addTearDown(() => dio.close(force: true));
    dio.interceptors.add(CookieManagerSql(jar));
    final original = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = original);
    final result = await dio.get<String>('http://127.0.0.1:${first.port}/?p=1',
        options: Options(headers: {'x-private': 'sample'}));
    expect(result.data, 'p=3');
    expect(seen, [true, false]);
    expect(hasSession, [true, false]);
    expect(result.realUri.port, other.port);
  });
}
