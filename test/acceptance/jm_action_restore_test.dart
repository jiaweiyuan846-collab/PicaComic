import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/network/cache_network.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/res.dart';

import '../fake_webdav.dart';

class _Jm extends JmNetwork {
  _Jm(this.reply) : super.create();
  final String reply;
  int posts = 0;

  Future<void> restore() => SessionGate.runRestore(() async {
        jm.data = {'account': ['A', 'dummy'], 'id': 2};
      });

  @override
  Future<Res<dynamic>> get(String url,
      {Map<String, String>? header,
      CacheExpiredTime expiredTime = CacheExpiredTime.long,
      bool isRetry = false}) async {
    await restore();
    return const Res({'daily_id': 'old'});
  }

  @override
  Future<Res<dynamic>> post(String url, String data) async {
    posts++;
    if (posts == 1) await restore();
    return Res({'type': reply, 'msg': 'EXP'});
  }
}

void main() {
  setUpAll(() async {
    await initTestApp();
    ComicSource.sources = [jm];
  });

  setUp(() {
    jm.data = {'account': ['B', 'dummy'], 'id': 1};
  });

  for (final response in ['add', 'del']) {
    test('JM: no move or second toggle after restore ($response)', () async {
      final client = _Jm(response);
      final result = await client.favorite('id', 'folder');
      expect(client.posts, 1);
      expect(result.errorMessage, '数据刚恢复，请重试');
    });
  }

  test('JM: do not submit a daily id fetched for a previous account', () async {
    final client = _Jm('daily');
    final result = await client.dailyChk();
    expect(client.posts, 0);
    expect(result.errorMessage, '数据刚恢复，请重试');
  });
}
