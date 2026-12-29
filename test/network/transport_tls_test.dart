import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/http_client.dart';
import 'package:pica_comic/network/webdav.dart';

import '../fake_webdav.dart';

// Use a fresh, in-memory test identity. No fixtures or machine trust changes.
Future<SecurityContext> _context() async {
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
  ]);
  if (generated.exitCode != 0) throw StateError('Test TLS setup failed');
  final bytes = ascii.encode(generated.stdout as String);
  return SecurityContext()
    ..useCertificateChainBytes(bytes)
    ..usePrivateKeyBytes(bytes);
}

void main() {
  late HttpServer server;
  late HttpServer tunnel;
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
    // Route the synthetic hostname only to the local server. A custom plain
    // socket factory would bypass HttpClient's TLS handshake entirely.
    tunnel = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    tunnel.listen((request) async {
      if (request.method != 'CONNECT') {
        request.response.statusCode = 400;
        await request.response.close();
        return;
      }
      final local = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
      final remote = await request.response.detachSocket(writeHeaders: false);
      try {
        remote.write('HTTP/1.1 200 OK\r\n\r\n');
        await Future.wait([
          remote.cast<List<int>>().pipe(local),
          local.cast<List<int>>().pipe(remote),
        ]);
      } on SocketException {
        // A client rejecting this certificate may reset the connection.
      } finally {
        remote.destroy();
        local.destroy();
      }
    });
    addTearDown(() async {
      await tunnel.close(force: true);
      appdata.settings[45] = '';
      await server.close(force: true);
      root.deleteSync(recursive: true);
    });
  });
  setUp(received.clear);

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

  test('a configured HTTPS IP WebDAV still accepts its local certificate',
      () async {
    resetSync();
    appdata.settings[45] = 'https://127.0.0.1:${server.port};;;/';
    await Webdav.downloadData();
    expect(received, contains('PROPFIND'));
  });
}
