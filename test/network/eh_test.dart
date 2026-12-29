import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/network/cache_network.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/res.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../fake_webdav.dart';

class _Eh extends EhNetwork {
  _Eh() : super.create();

  final pages = <String, Res<String>>{};
  bool failOnce = false;

  @override
  Future<Res<String>> post(String url, dynamic data,
          {Map<String, String>? headers}) async =>
      const Res('');

  @override
  Future<Res<String>> request(String url,
      {Map<String, String>? headers,
      CacheExpiredTime expiredTime = CacheExpiredTime.short,
      bool setNW = true}) async {
    if (failOnce) {
      failOnce = false;
      throw StateError('read failed');
    }
    return pages[url] ?? const Res.error('offline');
  }
}

void main() {
  late _Eh source;
  setUpAll(() async {
    final root = await initTestApp();
    SingleInstanceCookieJar(':memory:');
    addTearDown(() {
      SingleInstanceCookieJar.instance!.dispose();
      root.deleteSync(recursive: true);
    });
  });
  setUp(() => source = _Eh());

  test('reader link lookup handles failed, empty and out-of-range pages',
      () async {
    expect((await source.getReaderLink('book', 1)).errorMessage, 'offline');
    source.pages['book'] = const Res('<div id="gdt"></div>');
    expect((await source.getReaderLink('book', 1)).error, isTrue);
    source.pages['book'] = const Res(
        '<div id="gdt"><a href="one"></a><a href="two"></a></div>');
    source.pages['book?p=1'] = const Res('<div id="gdt"><a href="three"></a></div>');
    expect((await source.getReaderLink('book', 3)).data, 'three');
    expect((await source.getReaderLink('book', 4)).error, isTrue);
    expect((await source.getReaderLink('book', 0)).error, isTrue);
  });

  test('an exception cannot leave reader requests waiting forever', () async {
    source.failOnce = true;
    try {
      await source.getReaderLink('book', 1);
    } on StateError {
      // The request failed before it could produce a result.
    }
    expect(source.loadingReaderLinks, isEmpty);
    expect((await source.getReaderLink('book', 1)).errorMessage, 'offline');
  });

  test('offline gallery preserves category names and thumbnail geometry', () {
    final original = Gallery(
        'book', 'type', '', '', 3.5, null, '', {
          'artist': ['one'],
          'language': ['two']
        }, [], null, false, 'book', '47', 40, [], 'webp', 200, null);
    final restored = Gallery.fromJson(original.toJson());
    expect(restored.tags, original.tags);
    expect(restored.pageSize, 40);
    expect(restored.ext, 'webp');
    expect(restored.width, 200);
  });

  testWidgets('gallery cards tolerate missing ratings and short tags', (tester) async {
    source.pages['list'] = const Res(
        '<div class="gl1t"><a href="/g/1/">Title</a></div>');
    final result = await source.getGalleries('list');
    expect(result.data.galleries, hasLength(1));
    final comic = result.data.galleries.single;
    comic.tags.addAll(['x', 'language:']);
    final key = GlobalKey();
    await tester.pumpWidget(MaterialApp(home: SizedBox(key: key)));
    final tile = ehentai.comicTileBuilderOverride!(
        key.currentContext!, comic, null) as ComicTile;
    expect(tile.badge, isNull);
  });

  test('EH logout clears the last data used by the account and image views',
      () async {
    ComicSource.sources = [ehentai];
    EhNetwork.cache = source;
    addTearDown(() => EhNetwork.cache = null);
    final origin = Uri.parse(source.ehBaseUrl);
    source.cookieJar.saveFromResponse(origin, [
      for (final name in ['ipb_member_id', 'ipb_pass_hash', 'igneous'])
        Cookie(name, 'sample'),
    ]);
    await source.getCookies(true);
    expect(source.id.isNotEmpty && source.cookiesStr.isNotEmpty, isTrue);
    ehentai.account!.logout();
    expect(source.cookieJar.loadForRequest(origin), isEmpty);
    expect([source.id, source.hash, source.igneous, source.cookiesStr]
        .every((entry) => entry.isEmpty), isTrue);
  });

  test('EH logout removes legacy sessions migrated to API and forum hosts',
      () async {
    SharedPreferences.setMockInitialValues({
      'ehId': 'sample',
      'ehPassHash': 'sample',
    });
    ComicSource.sources = [ehentai];
    EhNetwork.cache = source;
    addTearDown(() => EhNetwork.cache = null);
    ehentai.data['account'] = 'sample';
    const hosts = ['api.e-hentai.org', 'forums.e-hentai.org'];
    for (final host in hosts) {
      await source.getCookies(false, 'https://$host/api.php');
      expect(source.id.isNotEmpty, isTrue);
    }
    ehentai.data['account'] = null;
    ehentai.account!.logout();
    for (final host in hosts) {
      await source.getCookies(false, 'https://$host/api.php');
      expect(source.id.isEmpty && source.hash.isEmpty, isTrue);
      expect(source.cookiesStr.contains('sample'), isFalse);
    }
  });

  test('EH empty favorite responses cannot confirm a change', () async {
    expect(await source.unfavorite('1', 'sample'), isFalse);
    expect(await source.unfavorite2('1'), isFalse);
    expect(await source.favorite('1', 'sample'), isFalse);
  });
}
