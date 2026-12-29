import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/jm_network/headers.dart';
import 'package:pica_comic/network/http_client.dart';
import 'package:pica_comic/network/webdav.dart';

import '../fake_webdav.dart';

// Use a fresh, in-memory test identity. No fixtures or machine trust changes.
Future<SecurityContext> _context({bool trusted = false}) async {
  var tool = 'openssl';
  if (Platform.isWindows) {
    final git = await Process.run('where.exe', ['git.exe']);
    for (final path in (git.stdout as String).split('\n')) {
      if (path.trim().isEmpty) continue;
      final candidate = File('${File(path.trim()).parent.parent.path}/usr/bin/openssl.exe');
      if (candidate.existsSync()) {
        tool = candidate.path;
        break;
      }
    }
  }
  final generated = await Process.run(tool, [
    'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
    '-subj', '/CN=localhost', '-keyout', '-', '-out', '-',
    '-addext', 'subjectAltName=DNS:localhost,DNS:mapped.invalid',
  ]);
  if (generated.exitCode != 0) throw StateError('Test TLS setup failed');
  final bytes = ascii.encode(generated.stdout as String);
  if (trusted) {
    // Trust only the public part in this test isolate.
    final pem = generated.stdout as String;
    SecurityContext.defaultContext.setTrustedCertificatesBytes(
        ascii.encode(pem.substring(pem.indexOf('-----BEGIN CERTIFICATE-----'))));
  }
  return SecurityContext()
    ..useCertificateChainBytes(bytes)
    ..usePrivateKeyBytes(bytes);
}

void main() {
  late HttpServer server;
  late ServerSocket tunnel;
  late HttpServer trusted;
  final hosts = <String>[];
  HttpClient fakeClient() =>
      ProxyHttpOverrides('PROXY 127.0.0.1:${tunnel.port}').createHttpClient(null);
  final received = <String>[];
  setUpAll(() async {
    final root = await initTestApp();
    HttpOverrides.global = ProxyHttpOverrides(null);
    appdata.settings[58] = '0';
    server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4, 0, await _context());
    server.listen((request) async {
      received.add(request.method);
      await request.drain<void>();
      if (request.method == 'PROPFIND') {
        request.response.statusCode = 207;
        request.response.write('<d:multistatus xmlns:d="DAV:"></d:multistatus>');
      } else {
        request.response.write('sample');
      }
      await request.response.close();
    }, onError: (_) {});
    trusted = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4, 0, await _context(trusted: true));
    trusted.listen((request) async {
      hosts.add(request.headers.host!);
      await request.drain<void>();
      request.response.write('ok');
      await request.response.close();
    }, onError: (_) {});
    // Parse the CONNECT authority directly. HttpServer rejects numeric
    // CONNECT targets before invoking its listener on some SDK versions.
    tunnel = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    tunnel.listen((remote) async {
      Socket? local;
      final headers = StringBuffer();
      try {
        await for (final bytes in remote) {
          if (local != null) {
            local.add(bytes);
            continue;
          }
          headers.write(ascii.decode(bytes));
          if (!headers.toString().contains('\r\n\r\n')) continue;
          final line = headers.toString().split('\r\n').first;
          final target = Uri.parse('https://${line.split(' ')[1]}');
          if (!line.startsWith('CONNECT ') ||
              ![server.port, trusted.port].contains(target.port)) {
            break;
          }
          local = await Socket.connect(InternetAddress.loopbackIPv4, target.port);
          local.listen(remote.add, onDone: remote.destroy,
              onError: (Object _) => remote.destroy());
          remote.write('HTTP/1.1 200 OK\r\n\r\n');
        }
      } on SocketException {
        // A client rejecting this certificate may reset the connection.
      } finally {
        remote.destroy();
        local?.destroy();
      }
    });
    addTearDown(() async {
      await tunnel.close();
      appdata.settings[45] = '';
      await trusted.close(force: true);
      await server.close(force: true);
      root.deleteSync(recursive: true);
    });
  });
  setUp(() {
    received.clear();
    hosts.clear();
    appdata.settings[58] = '0';
  });

  for (final proxy in [false, true]) {
    test('mapped TLS checks the original name via proxy=$proxy', () async {
      appdata.settings[58] = '1';
      File('${App.dataPath}/rule.json').writeAsStringSync(jsonEncode({
        'sni': ['mapped.invalid', 'wrong.invalid'],
        'rule': {'mapped.invalid': '127.0.0.1', 'wrong.invalid': '127.0.0.1'}
      }));
      await HttpOverrides.runZoned(() async {
        final dio = logDio();
        addTearDown(() => dio.close(force: true));
        final response = await dio.post<String>(
            'https://mapped.invalid:${trusted.port}/auth', data: 'sample');
        expect(response.data, 'ok');
        expect(hosts, ['mapped.invalid']);
        await expectLater(dio.get('https://wrong.invalid:${trusted.port}/'),
            throwsA(isA<DioException>()));
        await expectLater(dio.get('https://mapped.invalid:${server.port}/'),
            throwsA(isA<DioException>()));
        expect(hosts, hasLength(1));
        expect(received, isEmpty);
      }, createHttpClient: (_) => proxy
          ? fakeClient()
          : ProxyHttpOverrides(null).createHttpClient(null));
    });
  }

  for (final cover in [false, true]) {
    test('anonymous JM CDN images work with cover=$cover', () async {
      await HttpOverrides.runZoned(() async {
        final dio = logDio();
        addTearDown(() => dio.close(force: true));
        final path = cover ? 'albums/1_3x4.jpg' : 'photos/1/01.webp';
        final url = 'https://cdn-msp.example.invalid:${server.port}/media/$path';
        final options = Options(
            responseType: cover ? ResponseType.bytes : ResponseType.stream,
            headers: cover ? {} : getImgHeaders());
        final response = await dio.get<dynamic>(url, options: options);
        if (!cover) await (response.data as ResponseBody).stream.drain<void>();
        expect(received, ['GET']);
        for (final extra in [
          {'x-private': 'sample'},
          {'Referer': 'https://example.invalid/private'},
          {'X-Requested-With': 'private'},
        ]) {
          await expectLater(dio.get<dynamic>(url,
              options: options.copyWith(headers: {...?options.headers, ...extra})),
              throwsA(isA<DioException>()));
        }
        await expectLater(dio.get<dynamic>('$url?q=test', options: options),
            throwsA(isA<DioException>()));
        expect(received, ['GET']);
      }, createHttpClient: (_) => fakeClient());
    });
  }

  for (final host in ['127.0.0.1', 'cdn.example.invalid']) {
    test('ordinary clients reject untrusted TLS on $host', () async {
      final client = host == '127.0.0.1'
          ? ProxyHttpOverrides(null).createHttpClient(null)
          : fakeClient();
      addTearDown(() => client.close(force: true));
      final url = Uri.https('$host:${server.port}', '/');
      await expectLater(client.getUrl(url), throwsA(isA<HandshakeException>()));
      expect(received, isEmpty);
    });
  }

  test('only anonymous CDN image requests get the image exception', () async {
    await HttpOverrides.runZoned(() async {
      final dio = logDio();
      addTearDown(() => dio.close(force: true));
      final url = 'https://cdn.example.invalid:${server.port}/cover.jpg';
      final image = await dio.get<ResponseBody>(url,
          options: Options(responseType: ResponseType.stream));
      await image.data!.stream.drain<void>();
      expect(received, ['GET']);
      await expectLater(dio.get<ResponseBody>(url,
          options: Options(responseType: ResponseType.stream,
              headers: {'x-private': 'sample'})), throwsA(isA<DioException>()));
      expect(received, ['GET']);
    }, createHttpClient: (_) => fakeClient());
  });

  for (final proxy in [false, true]) {
    test('configured IP WebDAV accepts its local certificate via proxy=$proxy',
        () async {
      resetSync();
      appdata.settings[45] = 'https://127.0.0.1:${server.port};;;/';
      await HttpOverrides.runZoned(() => Webdav.downloadData(),
          createHttpClient: (_) => proxy
              ? fakeClient()
              : ProxyHttpOverrides(null).createHttpClient(null));
      expect(received, contains('PROPFIND'));
    });
  }
}
