import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/app_dio.dart';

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
}
