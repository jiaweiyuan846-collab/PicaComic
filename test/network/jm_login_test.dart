import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/res.dart';

import '../fake_webdav.dart';

class _Login extends JmNetwork {
  _Login(this.value) : super.create();

  final Object? value;
  int attempts = 0;

  @override
  String baseUrl = 'https://example.invalid';

  @override
  Future<Res<dynamic>> post(String url, String data) async {
    if (++attempts >= 4) return const Res.error('test stop');
    return Res(value);
  }

  @override
  Future<void> updateImgUrl(int index) async {}
}

class _RejectedSettings extends JmNetwork {
  _RejectedSettings(this.baseUrl) : super.create();

  @override
  final String baseUrl;
  int attempts = 0;

  @override
  Future<Res<dynamic>> post(String url, String data) async {
    if (++attempts >= 4) return const Res.error('test stop');
    return const Res({'username': 'sample', 'uid': 2});
  }
}

class _Blocked extends ComicSource {
  _Blocked() : super.named(key: 'jm', name: 'test', filePath: 'test');

  @override
  Future<void> saveData() async {
    await Future<void>.delayed(Duration.zero);
    throw const FileSystemException('simulated storage failure');
  }
}

void main() {
  final original = jmNetwork;
  setUpAll(() async {
    final root = await initTestApp();
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[15] = '0';
    appdata.settings[37] = '0';
    appdata.settings[45] = '';
    appdata.settings[58] = '0';
    appdata.settings[88] = '0';
    addTearDown(() => root.deleteSync(recursive: true));
  });
  setUp(() {
    ComicSource.sources = [jm];
    jm.data = {
      'name': 'before',
      'id': '1',
      'account': ['before', 'input']
    };
  });
  tearDown(() => jmNetwork = original);

  test('invalid JM identity never overwrites the current user', () async {
    for (final invalid in [
      {},
      {'username': '', 'uid': 2},
      {'username': 'sample', 'uid': null},
      {'username': 'sample', 'uid': {}},
      null,
    ]) {
      final before = Map.of(jm.data);
      final result = await _Login(invalid).login('sample', 'input');
      expect(result.error, isTrue);
      expect(jm.data['name'] == before['name'], isTrue);
      expect(jm.data['id'] == before['id'], isTrue);
      expect(identical(jm.data['account'], before['account']), isTrue);
    }
  });

  test('persistent denial after JM sign-in stops at one refresh', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final client = _RejectedSettings('http://127.0.0.1:${server.port}');
    jmNetwork = client;
    server.listen((request) async {
      request.response
        ..headers.contentType = ContentType.json
        ..statusCode = 401
        ..write('{"errorMsg":"請先登入會員"}');
      await request.response.close();
    });
    final result = await client.get('${client.baseUrl}/read');
    expect(result.error, isTrue);
    expect(client.attempts, 1);
    expect(jm.data['name'] == 'before', isTrue);
  });

  test('a JM storage failure is reported and restores the prior user', () async {
    final source = _Blocked()..data = jm.data;
    ComicSource.sources = [source];
    jmNetwork = _Login({'username': 'sample', 'uid': 2});
    final before = source.data['account'];
    final result = await jm.account!.login!('sample', 'input');
    expect(result.error, isTrue);
    expect(identical(source.data['account'], before), isTrue);
    expect(source.data['name'] == 'before', isTrue);
    expect(source.data['id'] == '1', isTrue);
  });
}
