import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/image_loader/cached_image.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/http_client.dart';

import '../fake_webdav.dart';

class _Context extends Fake implements BuildContext {}

void main() {
  test('EH thumbnail headers never capture a previous account', () async {
    final root = await initTestApp();
    final jar = SingleInstanceCookieJar(':memory:');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = ProxyHttpOverrides(null).createHttpClient(null);
    addTearDown(() async {
      client.close(force: true);
      await server.close(force: true);
      EhNetwork.cache = null;
      jar.dispose();
      root.deleteSync(recursive: true);
    });
    final received = <bool>[];
    server.listen((request) async {
      received.add(request.headers[HttpHeaders.cookieHeader] != null);
      request.response.add(png);
      await request.response.close();
    });

    final source = EhNetwork()..cookiesStr = 'sample';
    final cover = 'http://127.0.0.1:${server.port}/cover';
    final gallery = EhGalleryBrief('book', '', '', '', cover, 0, 'book', []);
    final tile = ehentai.comicTileBuilderOverride!(
        _Context(), gallery, null) as ComicTile;
    final resized = (tile.image as AnimatedImage).image as ResizeImage;
    final provider = resized.imageProvider as CachedImageProvider;
    source.cookiesStr = 'changed';

    // Replay just the headers created by the tile after switching accounts.
    final request = await client.getUrl(Uri.parse(provider.url));
    provider.headers?.forEach((key, value) => request.headers.set(key, value));
    await (await request.close()).drain<void>();
    expect(received, [false]);
    expect(provider.headers!.keys.any(
        (key) => key.toLowerCase() == HttpHeaders.cookieHeader), isFalse);
  });
}
