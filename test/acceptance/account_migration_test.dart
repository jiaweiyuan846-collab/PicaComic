import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/built_in/ht_manga.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/init.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sync_harness.dart';

void main() {
  late SingleInstanceCookieJar jar;
  setUpAll(() async {
    await initTestApp();
    jar = SingleInstanceCookieJar('${App.dataPath}/sessions.db');
  });
  tearDownAll(() {
    jar.dispose();
    SingleInstanceCookieJar.instance = null;
  });

  for (final (source, marker, field) in [
    (picacg, 'picacgAccount', 'picacgPassword'),
    (jm, 'jmName', 'jmPwd'),
    (ehentai, 'ehAccount', null),
    (htManga, 'htName', 'htPwd'),
  ]) {
    void setUpForSource() {
      source.data = {};
      SharedPreferences.setMockInitialValues({
        marker: 'older',
        if (field != null) field: 'test',
      });
    }

    test('${source.key} migration keeps newer login and options after restart',
        () async {
      setUpForSource();
      final newer = <String, dynamic>{
        'name': 'current',
        'account': field == null ? 'ok' : ['current', 'test'],
        'option': 42,
      };
      source.data = Map.of(newer);
      await source.saveData();
      source.data = {};
      await checkOldData();
      await source.loadData();
      expect(source.data['name'] == 'current', isTrue);
      expect(source.data['option'], 42);
      expect(source.data['account'] == 'ok' ||
          (source.data['account'] as List).first == 'current', isTrue);
      source.data.remove('account');
      await source.saveData();
      source.data = {};
      await checkOldData();
      await source.loadData();
      expect(source.isLogin, isFalse);
    });

    test('${source.key} migration retries a failed write and keeps options',
        () async {
      setUpForSource();
      source.data = {'option': 17, 'imageQuality': 'custom', 'appChannel': '2'};
      await source.saveData();
      source.data = {};
      final blocked = Directory('${App.dataPath}/comic_source/${source.key}.data.tmp')
        ..createSync();
      try {
        await checkOldData();
        expect((await SharedPreferences.getInstance()).containsKey(marker), isTrue);
        expect(source.isLogin, isFalse);
      } finally {
        blocked.deleteSync();
      }
      await checkOldData();
      source.data = {};
      await source.loadData();
      expect(source.data['option'], 17);
      expect(source.data['imageQuality'], 'custom');
      expect(source.data['appChannel'], '2');
      expect(source.isLogin, isTrue);
      expect((await SharedPreferences.getInstance()).containsKey(marker), isFalse);
    });
  }
}
