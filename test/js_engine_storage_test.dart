import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/cookie_jar.dart';

import 'fake_webdav.dart';

class _DelayedSource implements ComicSource {
  @override
  String get key => 'delayed';
  @override
  var data = <String, dynamic>{'item': 1};
  final saved = Completer<void>();
  @override
  Future<void> saveData() => saved.future;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() async {
    final root = await initTestApp();
    SingleInstanceCookieJar('${root.path}/cookies.db');
    await JsEngine().init();
  });

  test('R17 invalid JS messages never echo their payload to logs', () {
    LogManager.clear();
    JsEngine().runCode('''
      try {
        sendMessage({method: "save_data", key: "absent", data_key: "item",
                     data: "fixture_payload"});
      } catch (_) {}
    ''');
    final errors = LogManager.logs.where((log) => log.title == 'JsEngine');
    expect(errors, isNotEmpty);
    expect(errors.any((log) => log.content.contains('fixture_payload')), isFalse);
  });

  for (final method in ['save_data', 'delete_data']) {
    test('R15 JS waits for $method before reporting completion', () async {
      final source = _DelayedSource();
      ComicSource.sources.add(source);
      addTearDown(() => ComicSource.sources.remove(source));
      final result = JsEngine().runCode('''
        (async () => {
          await sendMessage({method:'$method', key:'delayed', data_key:'item', data:2});
          return true;
        })()
      ''');
      var completed = false;
      final done = Future<dynamic>.value(result).then((_) => completed = true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final premature = completed;
      source.saved.complete();
      await done;
      expect(premature, isFalse);
      expect(source.data['item'], method == 'save_data' ? 2 : null);
    });
  }

  test('R15 resetting waits for an in-flight write', () async {
    final source = _DelayedSource();
    ComicSource.sources.add(source);
    addTearDown(() => ComicSource.sources.remove(source));
    final previous = JsEngine();
    previous.runCode('''
      sendMessage({method:'save_data', key:'delayed', data_key:'item', data:2});
      undefined
    ''');
    final reset = Future<void>.sync(JsEngine.reset);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final retained = identical(previous, JsEngine());
    source.saved.complete();
    await reset;
    expect(retained, isTrue);
    expect(previous, isNot(same(JsEngine())));
  });

  test('R15 reset closes the old JS context and leaves the new one active', () async {
    final previous = JsEngine();
    await Future<void>.sync(JsEngine.reset);
    final current = JsEngine();
    expect(previous, isNot(same(current)));
    expect(() => previous.runCode('1'), throwsStateError);
    previous.dispose();
    expect(JsEngine(), same(current));
    expect(current.runCode('typeof ComicSource'), 'function');
  });

  test('parser cleans up globalThis.temp after success and failure', () async {
    ComicSource.sources.removeWhere((s) => s.key == 'temp_cleanup_ok');
    final parsed = await ComicSourceParser().parse('''
class TempCleanupOk extends ComicSource {
  name = "TempCleanupOk";
  key = "temp_cleanup_ok";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  comic = {};
}
''', 'temp_cleanup_ok.js');
    addTearDown(() => ComicSource.sources.remove(parsed));
    expect(JsEngine().runCode('typeof globalThis.temp'), 'undefined');
    expect(JsEngine().runCode('"temp" in globalThis'), isFalse);

    await expectLater(
      ComicSourceParser().parse('''
class TempCleanupBad extends ComicSource {
  name = "TempCleanupBad";
  key = "bad-key";
  version = "1.0.0";
  minAppVersion = "1.0.0";
  comic = {};
}
''', 'temp_cleanup_bad.js'),
      throwsA(isA<ComicSourceParseException>()),
    );
    expect(JsEngine().runCode('typeof globalThis.temp'), 'undefined');
    expect(JsEngine().runCode('"temp" in globalThis'), isFalse);
  });
}
