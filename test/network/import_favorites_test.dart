import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/cache_network.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/network/http_client.dart';
import 'package:pica_comic/network/jm_network/jm_models.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/net_fav_to_local.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/favorites/network_to_local.dart';

import '../fake_webdav.dart';

class _Favorites extends JmNetwork {
  _Favorites(this.sizes, {this.total = 21}) : super.create();

  final int total;
  final List<int> sizes;
  final calls = <int>[];

  @override
  String get baseUrl => 'https://example.invalid';

  @override
  Future<Res<dynamic>> get(String url,
      {Map<String, String>? header,
      CacheExpiredTime expiredTime = CacheExpiredTime.long,
      bool isRetry = false}) async {
    final page = int.parse(Uri.parse(url).queryParameters['page']!);
    calls.add(page);
    if (page > sizes.length) return const Res.error('extra request');
    return Res({
      'total': '$total',
      'list': List.generate(sizes[page - 1], (i) => {
        'id': '${(page - 1) * 20 + i}',
        'name': 'book${(page - 1) * sizes.first + i}',
        'author': 'sample',
        'category': {},
        'category_sub': {},
      }),
    });
  }
}

// Keep the real parsers and pagination URLs, but connect only to the fixture.
class _Loopback extends Fake implements HttpClient {
  _Loopback(this.port);

  final int port;
  final _inner = ProxyHttpOverrides(null).createHttpClient(null);

  @override
  Duration? connectionTimeout;

  @override
  set idleTimeout(Duration value) {}

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => _inner.openUrl(
      method, url.replace(scheme: 'http', host: '127.0.0.1', port: port));

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

String _body(String key, List<int> sizes, Uri uri) {
  final page = int.parse(uri.queryParameters['page'] ??
      RegExp(r'page-(\d+)').firstMatch(uri.path)?.group(1) ?? '1');
  final last = sizes.length;
  final ids = List.generate(sizes[page - 1], (i) => (page - 1) * 2 + i);
  switch (key) {
    case 'picacg':
      return jsonEncode({
        'data': {
          'comics': {
            'pages': ids.isEmpty ? 0 : last,
            'docs': [
              for (final i in ids)
                {
                  '_id': '$i',
                  'title': 'book$i',
                  'likesCount': 1,
                  'pagesCount': 1,
                  'thumb': {'fileServer': 'https://example.invalid', 'path': 'a'},
                }
            ]
          }
        }
      });
    case 'ehentai':
      return [
        '<html>',
        for (final i in ids) '<div class="gl1t"><a href="/g/$i/">book$i</a></div>',
        if (page < last)
          '<a id="dnext" href="https://example.invalid/?page=${page + 1}">Next</a>',
        '</html>',
      ].join();
    case 'htmanga':
      return [
        for (final i in ids)
          '<div class="asTB"><div class="asTBcell thumb"><div>'
              '<img src="//example.invalid/a"></div></div>'
              '<div class="box_cel u_listcon"><p class="l_catg"><span>today</span></p>'
              '<p class="l_title"><a href="/albums-index-aid-$i.html">book$i</a></p>'
              '<p class="l_detla">頁數：1</p>'
              '<p class="alopt"><a onclick="del-id-$i"></a></p></div></div>',
        '<div class="f_left paginator">',
        for (var p = 1; p <= last; p++)
          p == page ? '<span class="thispage">$p</span>' : '<a>$p</a>',
        '</div>',
      ].join();
    case 'nhentai':
      return [
        for (final i in ids)
          '<div class="gallery"><a href="/g/$i/"><img src="a"></a>'
              '<div class="caption">book$i</div></div>',
        '<section class="pagination">',
        if (page < last) '<a class="last" href="?page=$last">Last</a>',
        '</section>',
      ].join();
    default:
      throw StateError('Unexpected HTTP request for $key');
  }
}

Future<List<Res<List<BaseComic>>>> _pages(ComicSource source, List<int> sizes) async {
  if (source.key == 'hitomi') {
    // Hitomi has no remote favorites. Exercise the shared importer with its model.
    expect(source.favoriteData, isNull);
    return [
      for (var p = 0; p < sizes.length; p++)
        Res(List.generate(sizes[p], (i) => HitomiComicBrief(
            'book${p * 2 + i}', '', '', [], '', '', '', '')), subData: sizes.length),
    ];
  }

  final loader = LoadComicClass();
  final pages = <Res<List<BaseComic>>>[];
  // EH uses a cursor and signals completion with an empty result.
  final extra = source.key == 'ehentai' && sizes.last > 0 ? 1 : 0;
  if (source.key == 'jm') {
    JmNetwork.cache = _Favorites(sizes, total: sizes.reduce((a, b) => a + b));
  }
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    request.response.headers.contentType = ContentType.html;
    request.response.write(_body(source.key, sizes, request.uri));
    await request.response.close();
  });
  try {
    await HttpOverrides.runZoned(() async {
      if (source.key == 'nhentai') {
        await NhentaiNetwork().init();
        NhentaiNetwork().logged = true;
      }
      for (var p = 1; p <= sizes.length + extra; p++) {
        final res = await loader.loadComic(source.favoriteData!, p, '0');
        expect(res.success, isTrue, reason: '${source.key} page $p');
        pages.add(res);
      }
    }, createHttpClient: (_) => _Loopback(server.port));
  } finally {
    if (source.key == 'nhentai') NhentaiNetwork().dio.close(force: true);
    await server.close(force: true);
  }
  return pages;
}

Future<List<T>?> _import<T extends Object>(WidgetTester tester,
    GetFavoriteFunc<T> load, int? limit) async {
  final result = getFavorites<T>(tester.element(find.text('home')), load, null, limit);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pumpAndSettle();
  if (await result == null) {
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  }
  return result;
}

void main() {
  setUpAll(() async {
    final root = await initTestApp();
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    appdata.settings[31] = 'https://example.invalid';
    ComicSource.sources = ComicSource.builtIn;
    picacg.data = {'token': 'sample'};
    final jar = SingleInstanceCookieJar(':memory:');
    addTearDown(() {
      jar.dispose();
      root.deleteSync(recursive: true);
    });
  });

  for (final source in ComicSource.builtIn) {
    for (final sizes in [[1], [2, 2, 1], [2, 1], [2, 2], [0]]) {
      testWidgets('${source.key} import and sync $sizes', (tester) async {
        final pages = (await tester.runAsync(() => _pages(source, sizes)))!;
        if (source.key == 'htmanga' && sizes.length > 1) {
          expect(pages.first.subData, sizes.length);
          expect(pages.last.subData, sizes.length - 1);
        }
        await tester.pumpWidget(MaterialApp(
            navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
        for (final limit in <int?>[null, 6]) {
          final calls = <int>[];
          final books = await _import<BaseComic>(tester, (p) async {
            calls.add(p);
            return pages[p - 1];
          }, limit);
          expect(books?.map((b) => b.title),
              List.generate(sizes.reduce((a, b) => a + b), (i) => 'book$i'));
          expect(calls, List.generate(pages.length, (i) => i + 1));
        }
      });
    }
  }

  testWidgets('only the first page sets the target for import and sync', (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    for (final hint in [0, 1, null, 'unknown', 4]) {
      for (final limit in <int?>[null, 2]) {
        final books = await _import<int>(tester,
            (p) async => Res([p], subData: p == 1 ? 3 : hint), limit);
        expect(books, limit == null ? [1, 2, 3] : [1, 2]);
      }
    }
  });

  testWidgets('a cursor without a first count ends only on the empty page', (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    final books = await _import<int>(tester,
        (p) async => Res(p < 4 ? [p] : <int>[], subData: p == 2 ? 2 : null), null);
    expect(books, [1, 2, 3]);
  });

  testWidgets('a smaller hint cannot hide a missing final page', (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    final calls = <int>[];
    final books = await _import<int>(tester, (p) async {
      calls.add(p);
      return Res(p < 3 ? [p] : <int>[], subData: p == 1 ? 3 : 0);
    }, null);
    expect(books, isNull);
    expect(calls, [1, 2, 3]);
  });

  for (final sizes in [[20, 1], [20, 0], [0]]) {
    testWidgets('JM import uses the first page size for $sizes', (tester) async {
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
      final jm = _Favorites(sizes);
      final result = getFavorites<JmComicBrief>(tester.element(find.text('home')),
          (page) => jm.getFolderComicsPage('0', page), null, null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(jm.calls, sizes.length == 1 ? [1] : [1, 2]);
      if (sizes.last == 1) {
        expect((await result)?.map((c) => c.id), List.generate(21, (i) => '$i'));
      } else {
        expect(await result, isNull);
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();
      }
    });
  }

  testWidgets('cancelling after a page discards the incomplete import',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    final next = Completer<Res<List<int>>>();
    var calls = 0;
    final result = getFavorites<int>(tester.element(find.text('home')), (page) {
      calls++;
      if (page == 1) return Future.value(const Res([1], subData: 2));
      return next.future;
    }, null, null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, 2);
    await tester.tap(find.byType(TextButton));
    await tester.pump();
    next.complete(const Res([2], subData: 2));
    await tester.pumpAndSettle();
    expect(await result, isNull);
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('a failed page discards previously fetched items', (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    final result = getFavorites<int>(tester.element(find.text('home')),
        (page) async => page == 1
            ? const Res([1], subData: 2)
            : const Res.error('offline'), null, null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(await result, isNull);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('a completed import returns every page once', (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    final result = getFavorites<int>(tester.element(find.text('home')),
        (page) async => Res([page], subData: 2), null, null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(await result, [1, 2]);
  });

  testWidgets('an empty second page cannot finish an announced three-page import',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    for (final limit in <int?>[null, 6]) {
      final result = getFavorites<int>(tester.element(find.text('home')),
          (page) async => Res(page == 1 ? [1] : <int>[], subData: 3),
          null, limit);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(await result, isNull);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    }
  });
}
