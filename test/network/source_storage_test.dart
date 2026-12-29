import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/network/cookie_jar.dart';

import '../fake_webdav.dart';

// The regular desktop test setup builds the ZIP library alone. Always
// exercise the disk failure, adding the JS login path when QuickJS is present.
bool _hasQuickJs() {
  final name = Platform.isWindows
      ? 'flutter_qjs_plugin.dll'
      : Platform.isMacOS
          ? 'flutter_qjs.framework/flutter_qjs'
          : 'libflutter_qjs_plugin.so';
  try {
    DynamicLibrary.open(name);
    return true;
  } on ArgumentError {
    return false;
  }
}

void main() {
  final withJs = _hasQuickJs();
  test(withJs
      ? 'custom login waits for a successful source file replacement'
      : 'failed source file replacement preserves the saved account', () async {
    final root = await initTestApp();
    addTearDown(() => root.deleteSync(recursive: true));
    final source = ComicSource.named(key: 'fake', name: 'test', filePath: 'test');
    final prior = ['before', 'input'];
    source.data['account'] = prior;
    await source.saveData();
    final block = Directory('${App.dataPath}/comic_source/fake.data.tmp')
      ..createSync();
    source.data['account'] = ['next', 'input'];
    await expectLater(source.saveData(), throwsA(isA<FileSystemException>()));
    await source.loadData();
    expect(source.data['account'].first == 'before', isTrue);
    if (!withJs) return;

    final jar = SingleInstanceCookieJar(':memory:');
    addTearDown(() {
      JsEngine().dispose();
      jar.dispose();
    });
    await JsEngine().init();
    ComicSource.sources = [];
    final parsed = await ComicSourceParser().parse('''
class Sample extends ComicSource {
  key = "fake";
  name = "sample";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  comic = {};
  account = { login() {} };
}
''', 'test');
    ComicSource.sources.add(parsed);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final before = parsed.data['account'];
    final login = parsed.account!.login!;
    expect((await login('next', 'input')).error, isTrue);
    expect(identical(parsed.data['account'], before), isTrue);
    await source.loadData();
    expect(source.data['account'].first == 'before', isTrue);
    block.deleteSync();
    expect((await login('next', 'input')).data, isTrue);
    await source.loadData();
    expect(source.data['account'].first == 'next', isTrue);
  });
}
