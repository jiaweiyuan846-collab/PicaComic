import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/image_loader/stream_image_provider.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/res.dart';
import 'package:sqlite3/open.dart';

import 'fake_webdav.dart' show png;

class _GallerySource implements EhNetwork {
  _GallerySource(this.host, {this.manual = false});
  final bool manual;
  final String host;

  @override
  String get cookiesStr => manual ? 'fixture' : '';

  @override
  String get ehBaseUrl => 'https://exhentai.org';

  @override
  Future<Res<String>> getReaderLink(String gLink, int page) async =>
      Res('$host/s/first/1-1');

  @override
  Future<Res<String>> apiRequest(Map<String, dynamic> data,
          {Map<String, String>? headers}) async =>
      Res(jsonEncode({
        'i': '$host/0.png',
        's': '',
        'i6': '',
        'i3': '<img src="$host/0.png" style="">',
      }));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    final root = Directory.systemTemp.createTempSync('pica-cache-test-');
    if (Platform.isWindows) {
      open.overrideFor(OperatingSystem.windows,
          () => DynamicLibrary.open('winsqlite3.dll'));
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => root.path);
    await App.init();
    SingleInstanceCookieJar('${root.path}/cookies.db');
  });

  for (final multi in [false, true]) {
    test('R16 EH reader sends no site credentials to the returned image host ($multi)', () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = <bool>[];
      server.listen((request) {
        received.add(request.headers.value(HttpHeaders.cookieHeader) != null);
        request.response..add(png)..close();
      });
      final host = 'http://127.0.0.1:${server.port}';
      final original = EhNetwork.cache;
      addTearDown(() => EhNetwork.cache = original);
      EhNetwork.cache = _GallerySource(host, manual: true);
      final gallery = Gallery.fromJson({
        'title': 'mock', 'type': '', 'time': '', 'uploader': '', 'stars': 0.0,
        'coverPath': '', 'favorite': false, 'link': '$host/g/2/a/',
        'maxPage': '1', 'tags': <String, dynamic>{},
        'auth': multi ? {'mpvKey': '', 'imgKey': ''} : {'showKey': ''},
      });
      expect((await ImageManager().getEhImageNew(gallery, 1).last).data, png);
      expect(received, [false]);
    });
  }

  test('R16 EH site credentials are restricted to the exact HTTPS origin', () {
    final original = EhNetwork.cache;
    addTearDown(() => EhNetwork.cache = original);
    EhNetwork.cache = _GallerySource('', manual: true);
    expect(ImageManager.isEhSite('https://exhentai.org/page'), isTrue);
    for (final url in [
      'http://exhentai.org/page',
      'https://exhentai.org:444/page',
      'https://exhentai.org.example.invalid/page',
      'https://example.invalid/?host=exhentai.org',
    ]) {
      expect(ImageManager.isEhSite(url), isFalse);
    }
    const path = 'https://example.invalid/s.exhentai.org';
    expect(ImageManager.ehCoverUrl(path), path);
  });

  test('R16 EH cover URL rewriting cannot forward a site header', () {
    final original = EhNetwork.cache;
    addTearDown(() => EhNetwork.cache = original);
    EhNetwork.cache = _GallerySource('', manual: true);
    final gallery = Gallery.fromJson({
      'title': 'mock', 'type': '', 'time': '', 'uploader': '', 'stars': 0.0,
      'coverPath': 'https://s.exhentai.org/mock', 'favorite': false,
      'link': '', 'maxPage': '1', 'tags': <String, dynamic>{},
    });
    final item = EhDownloadingItem(gallery, () {}, () {}, () async {}, 'eh1', 0);
    expect(Uri.parse(item.cover).host, 'ehgt.org');
    expect(item.headers.keys.map((k) => k.toLowerCase()), isNot(contains('cookie')));
  });

  test('R16 stale thumbnail headers are dropped after sign-out', () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final received = <bool>[];
    server.listen((request) {
      received.add(request.headers.value(HttpHeaders.cookieHeader) != null);
      request.response..add(png)..close();
    });
    final original = EhNetwork.cache;
    addTearDown(() => EhNetwork.cache = original);
    EhNetwork.cache = _GallerySource('', manual: true);
    final headers = {'cOoKiE': EhNetwork().cookiesStr};
    expect(headers.values.single, isNotEmpty);
    EhNetwork.cache = _GallerySource('');
    await ImageManager().getImage(
        'http://127.0.0.1:${server.port}/stale', headers).last;
    expect(received, [false]);
  });

  test('R16 a manual EH header never reaches an unrelated thumbnail URL', () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final received = <bool>[];
    server.listen((request) {
      received.add(request.headers.value(HttpHeaders.cookieHeader) != null);
      request.response..add(png)..close();
    });
    final original = EhNetwork.cache;
    addTearDown(() => EhNetwork.cache = original);
    EhNetwork.cache = _GallerySource('', manual: true);
    await ImageManager().getImage('http://127.0.0.1:${server.port}/thumbnail',
        {'cOoKiE': EhNetwork().cookiesStr}).last;
    expect(received, [false]);
  });

  for (final multi in [false, true]) {
    test('EH saves the full chunked response (multi-viewer: $multi)', () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        request.response
          ..headers.contentType = ContentType('image', 'png')
          ..add(png)
          ..close();
      });
      final host = 'http://127.0.0.1:${server.port}';
      final original = EhNetwork.cache;
      addTearDown(() => EhNetwork.cache = original);
      EhNetwork.cache = _GallerySource(host);
      final gallery = Gallery.fromJson({
        'title': 'test',
        'type': '',
        'time': '',
        'uploader': '',
        'stars': 0.0,
        'coverPath': '',
        'favorite': false,
        'link': '$host/g/1/a/',
        'maxPage': '1',
        'tags': <String, dynamic>{},
        'auth': multi ? {'mpvKey': '', 'imgKey': ''} : {'showKey': ''},
      });
      final page = await ImageManager().getEhImageNew(gallery, 1).last;
      expect(page.data, png);
      expect(page.getFile().readAsBytesSync(), png);
      expect(page.currentBytes, png.length);
    });
  }

  test('JM stores the processed image exactly once', () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      request.response
        ..add(png)
        ..close();
    });
    final page = await ImageManager()
        .getJmImage('http://127.0.0.1:${server.port}/0.png', {},
            epsId: '1', scrambleId: '2', bookId: '0')
        .last;
    expect(page.data, png);
    expect(page.getFile().readAsBytesSync(), png);
  });

  test('abandoning a page before the request releases its cache file', () async {
    final first = await ImageManager().getImage('unused').first;
    expect(first.finished, isFalse);
    await CacheManager().clear();
    expect(first.getFile().existsSync(), isFalse);
    expect(ImageManager.haveTask, isFalse);
  });

  for (final sameOrigin in [true, false]) {
    test('R20 custom image login follows the original origin (same=$sameOrigin)', () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = <String, bool>{};
      server.listen((request) {
        final signed = request.headers.value(HttpHeaders.authorizationHeader) ==
            server.port.toString();
        received[request.uri.path] = signed;
        if (sameOrigin && !signed) {
          request.response.statusCode = HttpStatus.unauthorized;
        } else {
          request.response.add(png);
        }
        request.response.close();
      });
      final origin = Uri.parse('http://127.0.0.1:${server.port}');
      String page(String name) =>
          origin.replace(port: sameOrigin ? server.port : 1, path: '/$name').toString();
      Map<String, dynamic> configure(String url) => {
        'url': origin.replace(path: '/images${Uri.parse(url).path}').toString(),
        'headers': {'aUtHoRiZaTiOn': server.port.toString()},
      };
      final source = ComicSource.named(
        name: 'Test',
        key: 'image-test',
        filePath: '',
        getImageLoadingConfig: (url, id, ep) => configure(url),
        getThumbnailLoadingConfig: configure,
      );
      ComicSource.sources.add(source);
      addTearDown(() => ComicSource.sources.remove(source));
      final comic = ComicInfoData('Test', '', '', '', {}, null, null, null,
          0, null, source.key, 'book');
      final item = CustomDownloadingItem(comic, [], () {}, () {}, () async {}, 'item')
        ..links = {0: [page('download')]};
      final manager = ImageManager();
      await manager.getCustomImage(page('read'), 'book', 'book', source.key).last;
      await item.downloadImage(page('download')).last;
      await manager.getCustomThumbnail(page('thumb'), source.key).last;
      expect(received, {
        '/images/read': sameOrigin,
        '/images/download': sameOrigin,
        '/images/thumb': sameOrigin,
      });
    });
  }

  test('a missing source does not block a later image or thumbnail', () async {
    addTearDown(ImageManager.clearTasks);
    final images = ImageManager();
    await expectLater(images.getCustomImage('page', 'id', 'ep', 'missing').last,
        throwsA(anything));
    await expectLater(images.getCustomThumbnail('cover', 'missing').last,
        throwsA(anything));
    expect(ImageManager.loadingItems, isEmpty);
  });

  test('bad decoded bytes do not survive a retry in the memory cache', () async {
    var calls = 0;
    final provider = StreamImageProvider(() async* {
      final bytes = ++calls == 1 ? Uint8List(4) : png;
      yield DownloadProgress(bytes.length, bytes.length, '', '', bytes);
    }, 'retry');
    Future<void> load() async {
      final done = Completer<void>();
      final stream = provider.resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener((image, _) {
        image.dispose();
        done.complete();
      }, onError: (e, _) => done.completeError(e));
      stream.addListener(listener);
      try {
        await done.future;
      } finally {
        stream.removeListener(listener);
      }
    }

    await expectLater(load(), throwsA(anything));
    await load();
    expect(calls, 2);
  });

  test('waiting for an image neither delays the first nor lets two in',
      () async {
    final images = ImageManager();
    final watch = Stopwatch()..start();
    await images.wait('a');
    expect(watch.elapsedMilliseconds, lessThan(90));
    int running = 1, most = 1;
    Future<void> load() async {
      await images.wait('a');
      running++;
      if (running > most) most = running;
      await Future.delayed(const Duration(milliseconds: 20));
      running--;
      ImageManager.loadingItems.remove('a');
    }

    final others = [load(), load(), load()];
    await Future.delayed(const Duration(milliseconds: 20));
    expect(running, 1);
    running--;
    ImageManager.loadingItems.remove('a');
    await Future.wait(others);
    expect(most, 1);
  });

  test('the cache keeps the newest files within its limit', () async {
    final cache = CacheManager()..setLimitSize(1);
    await cache.checkCache();
    final data = Uint8List(200 * 1024);
    for (int i = 0; i < 8; i++) {
      if (i.isEven) {
        await cache.writeCache('$i', data, 100000 + i);
      } else {
        final file = await cache.openWrite('$i');
        await file.writeBytes(data);
        await file.close();
      }
    }
    expect(cache.currentSize, lessThanOrEqualTo(1024 * 1024));
    expect(cache.currentSize, greaterThan(600 * 1024));
    int stored = 0;
    for (final file in Directory(CacheManager.cachePath)
        .listSync(recursive: true)
        .whereType<File>()) {
      stored += file.lengthSync();
    }
    expect(cache.currentSize, stored);
    expect(await cache.findCache('0'), isNull);
    expect(await cache.findCache('7'), isNotNull);
  });

  test('clearing the cache does not cut off an image that is loading',
      () async {
    final cache = CacheManager()..setLimitSize(100);
    await cache.writeCache('old', Uint8List(10));
    final caching = await cache.openWrite('loading');
    // More than what is kept in memory, so the start is already in the file.
    await caching.writeBytes(Uint8List(1500 * 1024));
    await cache.clear();
    expect(await cache.findCache('old'), isNull);
    // Another image can be saved to the same folder.
    caching.file.parent.createSync(recursive: true);
    await caching.writeBytes(Uint8List(100));
    await caching.close();
    final path = await cache.findCache('loading');
    expect(File(path!).lengthSync(), 1500 * 1024 + 100);
    await cache.clear();
    expect(File(path).existsSync(), isFalse);
  });
}
