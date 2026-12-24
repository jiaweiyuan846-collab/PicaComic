import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:sqlite3/open.dart';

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
}
