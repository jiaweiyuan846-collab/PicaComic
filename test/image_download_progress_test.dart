@Timeout(Duration(minutes: 2))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/res.dart';

import 'fake_webdav.dart';

class _Transform extends JSInvokable {
  int calls = 0;

  @override
  Uint8List invoke(List args, [dynamic thisVal]) {
    calls++;
    return Uint8List.fromList([...args.cast<int>(), 7]);
  }

  @override
  void destroy() {}
}

void main() {
  final manager = DownloadManager();
  const sourceKey = 'fixture';
  late Directory root;
  late HttpServer server;
  late String origin;
  late HttpOverrides? previous;

  setUpAll(() async {
    root = await initTestApp();
    previous = HttpOverrides.current;
    HttpOverrides.global = null;
    SingleInstanceCookieJar('${root.path}/cookies.db');
  });

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = 'http://127.0.0.1:${server.port}';
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });

  tearDown(() async {
    if (manager.isDownloading) manager.pause();
    await server.close(force: true);
    await manager.idle;
    manager.dispose();
    await deleteLibraries();
    await CacheManager().clear();
    ComicSource.sources.removeWhere((s) => s.key == sourceKey);
  });

  tearDownAll(() {
    HttpOverrides.global = previous;
    SingleInstanceCookieJar.instance?.dispose();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // The cache database may still be open on Windows.
    }
  });

  for (final mode in [
    'fixed-auth',
    'fixed',
    'no-length',
    'wrong-length',
    'chunked',
    'ordinary',
  ]) {
    test('R22 real queue $mode', () async {
      final url = '$origin/$mode.png';
      final ordinary = mode == 'ordinary';
      final auth = mode == 'fixed-auth';
      final id = ordinary ? 'Ht101' : '$sourceKey-101';
      final key = ordinary
          ? url
          : ImageManager.customImageKey(sourceKey, '101', '101', url);
      final page = File('${manager.path}/Book/0.png');
      final signed = <bool>[];
      final premature = <bool>[];
      server.listen((request) async {
        final response = request.response;
        final authorized = request.headers.value(HttpHeaders.authorizationHeader) ==
            server.port.toString();
        signed.add(authorized);
        if (auth && !authorized) {
          response.statusCode = HttpStatus.unauthorized;
        } else if (mode == 'no-length' ||
            mode == 'wrong-length' && signed.length == 1) {
          // Close-delimited image, or a truncated HTTP body on the first try.
          final socket = await response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n'
              'Connection: close\r\n');
          if (mode == 'wrong-length') {
            socket.write('Content-Length: ${png.length + 1}\r\n');
          }
          socket.write('\r\n');
          socket.add(png);
          await socket.close();
          return;
        } else if (mode == 'chunked') {
          response.headers.chunkedTransferEncoding = true;
          response.add(png.sublist(0, 33));
          await response.flush();
          response.add(png.sublist(33));
        } else {
          if (mode == 'wrong-length') {
            premature.add(manager.isExists(id) || page.existsSync() ||
                await CacheManager().findCache(key) != null);
          }
          response.headers.contentType = ContentType('image', 'png');
          response.contentLength = png.length;
          response.add(png);
        }
        await response.close();
      });

      expect(await CacheManager().findCache(key), isNull);
      if (ordinary) {
        manager.addHtDownload(const HtComicInfo(
            '101', '', 'Book', '', 1, {}, '', '', '', 0, []));
        // Supply the page list before onStart finishes, without a remote source.
        manager.downloading.single.links = {0: [url]};
      } else {
        ComicSource.sources.add(ComicSource.named(
          name: 'Fixture',
          key: sourceKey,
          filePath: '',
          loadComicPages: (_, __) async => Res([url]),
          getImageLoadingConfig: auth
              ? (_, __, ___) => {
                    'headers': {
                      HttpHeaders.authorizationHeader: server.port.toString(),
                    },
                  }
              : null,
        ));
        manager.addCustomDownload(const ComicInfoData('Book', '', '', '', {},
            null, null, null, 0, null, sourceKey, '101'), [0]);
      }

      while (manager.isDownloading) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await manager.idle;
      expect(
          (manager.error, manager.isQueued(id), page.existsSync(), manager.isExists(id)),
          (false, false, true, true),
          reason: 'signed requests: $signed');
      expect(signed, List.filled(mode == 'wrong-length' ? 2 : 1, auth));
      if (mode == 'wrong-length') expect(premature, [false]);
      expect(page.readAsBytesSync(), png);
      expect(manager.getImage(id, 0, 0).readAsBytesSync(), png);
      expect(await manager.getComicLength(id), 1);
      expect(File((await CacheManager().findCache(key))!).readAsBytesSync(), png);
    });
  }

  for (final kind in ['reader', 'thumbnail', 'ordinary']) {
    test('R22 stream $kind completes once after the cache is readable', () async {
      final url = '$origin/$kind.png';
      final transform = _Transform();
      server.listen((request) {
        request.response
          ..contentLength = png.length
          ..add(png)
          ..close();
      });
      ComicSource.sources.add(ComicSource.named(
        name: 'Fixture',
        key: sourceKey,
        filePath: '',
        getImageLoadingConfig: (_, __, ___) => {'onResponse': transform},
        getThumbnailLoadingConfig: (_) => {'onResponse': transform},
      ));
      final images = ImageManager();
      final key = switch (kind) {
        'reader' => ImageManager.customImageKey(sourceKey, 'book', 'ep', url),
        'thumbnail' => '$sourceKey$url',
        _ => url,
      };
      Stream<DownloadProgress> load() => switch (kind) {
        'reader' => images.getCustomImage(url, 'book', 'ep', sourceKey),
        'thumbnail' => images.getCustomThumbnail(url, sourceKey),
        _ => images.getImage(url),
      };
      final expected = kind == 'ordinary' ? png : [...png, 7];
      for (final cached in [false, true]) {
        var finished = false;
        await for (final event in load()) {
          expect(finished, isFalse);
          if (!event.finished) continue;
          finished = true;
          expect(await CacheManager().findCache(key), event.savePath);
          expect(event.getFile().readAsBytesSync(), expected);
          if (!cached) expect(event.data, expected);
        }
        expect(finished, isTrue);
        expect(transform.calls, kind == 'ordinary' ? 0 : 1);
      }
    });
  }

  for (final chunked in [false, true]) {
    test('JM image progress does not regress before completion (chunked=$chunked)',
        () async {
      final url = '$origin/jm-${chunked ? "chunked" : "fixed"}.png';
      server.listen((request) async {
        final response = request.response;
        response.headers.contentType = ContentType('image', 'png');
        if (chunked) {
          response.headers.chunkedTransferEncoding = true;
          response.add(png.sublist(0, 33));
          await response.flush();
          response.add(png.sublist(33));
        } else {
          response.contentLength = png.length;
          response.add(png);
        }
        await response.close();
      });

      final events = await ImageManager()
          .getJmImage(url, null,
              epsId: '100', scrambleId: '220980', bookId: '1')
          .toList();
      expect(events, isNotEmpty);
      double maxRatio = 0;
      var finishedCount = 0;
      for (final event in events) {
        final ratio = event.currentBytes / event.expectedBytes;
        expect(ratio, greaterThanOrEqualTo(maxRatio),
            reason: 'progress regressed from $maxRatio to $ratio '
                '(${event.currentBytes}/${event.expectedBytes})');
        maxRatio = ratio;
        if (event.finished) {
          finishedCount++;
          expect(ratio, 1.0);
          expect(event.getFile().readAsBytesSync(), png);
        } else {
          expect(ratio, lessThan(1.0));
        }
      }
      expect(finishedCount, 1);
      expect(events.last.finished, isTrue);
    });
  }
}
