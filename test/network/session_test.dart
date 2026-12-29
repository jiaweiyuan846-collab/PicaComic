import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/network/cookie_jar.dart';

import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';

import '../fake_webdav.dart';

void main() {
  late CookieJarSql jar;
  final site = Uri.https('reader.example.invalid', '/books/start');

  setUpAll(() async {
    final root = await initTestApp();
    addTearDown(() => root.deleteSync(recursive: true));
  });
  setUp(() {
    jar = CookieJarSql(':memory:');
    addTearDown(jar.dispose);
  });

  test('a secure entry is not sent over cleartext', () {
    jar.saveFromResponse(site, [Cookie('test', 'a')..secure = true]);
    expect(jar.loadForRequest(site), hasLength(1));
    expect(jar.loadForRequest(site.replace(scheme: 'http')), isEmpty);
  });

  test('path matching requires a segment boundary and prefers the closer path',
      () {
    jar.saveFromResponse(site, [
      Cookie('test', 'a')..path = '/',
      Cookie('test', 'b')..path = '/books',
    ]);
    expect(jar.loadForRequest(site.replace(path: '/bookshelf')), hasLength(1));
    expect(jar.loadForRequestCookieHeader(site).endsWith('b'), isTrue);
  });

  test('reject unrelated domains and keep host-only updates on that host', () {
    final other = Uri.https('other.invalid', '/');
    jar.saveFromResponse(site, [Cookie('test', 'a')..domain = other.host]);
    expect(jar.loadForRequest(other), isEmpty);
    jar.saveFromResponse(site, [
      Cookie('test', 'a')..domain = '.example.invalid',
    ]);
    jar.saveFromResponse(site, [Cookie('test', 'b')]);
    final sibling = site.replace(host: 'sibling.example.invalid');
    expect(jar.loadForRequest(sibling).single.value == 'a', isTrue);
    expect(jar.loadForRequestCookieHeader(site).endsWith('b'), isTrue);
  });

  test('server defaults use the response directory and respect domain scope', () {
    final sample = Cookie('test', 'a')..domain = 'example.invalid';
    jar.saveFromResponseCookieHeader(site, [sample.toString()]);
    final other = site.replace(host: 'other.example.invalid');
    expect(jar.loadForRequest(other), hasLength(1));
    expect(jar.loadForRequest(other.replace(path: '/news')), isEmpty);
  });

  test('server max-age wins over expires and can remove a saved entry', () {
    final future = DateTime.now().add(const Duration(days: 1));
    jar.saveFromResponse(site, [Cookie('test', 'a')..maxAge = 3600]);
    expect(jar.loadForRequest(site).single.expires, isNotNull);
    jar.saveFromResponse(site, [
      Cookie('test', 'b')
        ..expires = future
        ..maxAge = 0,
    ]);
    expect(jar.loadForRequest(site), isEmpty);
  });

  test('logout clears the root session even with no explicit path', () async {
    final instance = SingleInstanceCookieJar(':memory:');
    final network = NhentaiNetwork()..baseUrl = 'https://example.invalid';
    addTearDown(() {
      instance.dispose();
      SingleInstanceCookieJar.instance = null;
    });
    final origin = Uri.parse(network.baseUrl);
    instance.saveFromResponse(origin, [Cookie('sessionid', 'a')]);
    await network.init();
    expect(network.logged, isTrue);
    network.logout();
    expect(instance.loadForRequest(origin), isEmpty);
    await network.init();
    expect(network.logged, isFalse);
  });

  for (final remove in [false, true]) {
    test('explicit domain replaces a legacy bare record, remove=$remove', () {
      jar.saveFromResponse(site, [
        Cookie('test', 'old')..domain = site.host,
        Cookie('test', 'other')..path = '/separate',
      ]);
      final update = Cookie('test', 'new')
        ..domain = site.host
        ..path = '/';
      if (remove) update.maxAge = 0;
      jar.saveFromResponseCookieHeader(site, [update.toString()]);
      expect(jar.loadForRequest(site).length, remove ? 0 : 1);
      if (!remove) {
        expect(jar.loadForRequest(site).single.value == 'new', isTrue);
      }
      expect(jar.loadForRequest(site.replace(path: '/separate'))
          .any((c) => c.value == 'other'), isTrue);
    });
  }

  test('a host-only update withdraws the previous dotted identity', () {
    jar.saveFromResponse(site, [Cookie('test', 'old')..domain = '.${site.host}']);
    jar.saveFromResponse(site, [Cookie('test', 'new')]);
    expect(jar.loadForRequest(site), hasLength(1));
    expect(jar.loadForRequest(site.replace(host: 'sub.${site.host}')), isEmpty);
  });
}
