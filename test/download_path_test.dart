import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/tools/io_tools.dart';

import 'fake_webdav.dart';

void main() {
  late Directory root, source, target;
  final manager = DownloadManager();

  setUpAll(() async => root = await initTestApp());
  setUp(() async {
    source = root.createTempSync('from-');
    target = root.createTempSync('to-');
    appdata.settings[22] = source.path;
    await manager.init();
  });
  tearDown(() => manager.dispose());
  tearDownAll(() => root.deleteSync(recursive: true));

  File page(Directory dir, String name, [String data = 'original']) =>
      File('${dir.path}/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync(data);

  void expectUnchanged(File original) {
    expect(manager.path, source.path);
    expect(appdata.settings[22], source.path);
    expect(original.readAsStringSync(), 'original');
    expect(manager.seriesNames, isA<Map<String, String>>());
  }

  test('a conflict in a subfolder keeps both libraries, then a retry works',
      () async {
    final original = page(source, 'book/ep/0.png');
    page(source, 'another/0.png');
    final other = page(target, 'book/ep/0.png', 'other');
    await expectLater(
        copyDirectory(source, target), throwsA(isA<FileSystemException>()));
    expect(original.readAsStringSync(), 'original');
    expect(other.readAsStringSync(), 'other');
    final res = await manager.updatePath(target.path);
    expect(res, contains('目标已有同名文件'));
    expectUnchanged(original);
    expect(other.readAsStringSync(), 'other');
    // Nothing that was already copied is left behind.
    expect(target.listSync(), hasLength(1));

    Directory('${target.path}/book').deleteSync(recursive: true);
    expect(await manager.updatePath(target.path), 'ok');
    expect(File('${target.path}/another/0.png').existsSync(), isTrue);
  });

  test('a page that cannot be read keeps the library', () async {
    final original = page(source, 'book/0.png');
    final locked = page(source, 'book/ep/1.png').openSync(mode: FileMode.append)
      ..lockSync(FileLock.exclusive);
    addTearDown(locked.closeSync);
    expect(await manager.updatePath(target.path), isNot('ok'));
    expectUnchanged(original);
    expect(target.listSync(), isEmpty);
  }, skip: !Platform.isWindows);

  test('same directory is a no-op, nested directories are refused', () async {
    final original = page(source, 'page');
    final child = Directory('${source.path}/child')..createSync();
    expect(await manager.updatePath('${source.path}/.'), 'ok');
    expect(await manager.updatePath(child.path), isNot('ok'));
    expect(await manager.updatePath(root.path), isNot('ok'));
    expect(child.listSync(), isEmpty);
    expectUnchanged(original);
  });

  test('a missing directory is refused', () async {
    final original = page(source, 'page');
    expect(await manager.updatePath('${root.path}/missing'), isNot('ok'));
    expectUnchanged(original);
  });

  test('a failed settings write keeps the path, pages and database', () async {
    final original = page(source, 'page');
    manager.setSeries(['book'], 'series');
    await appdata.updateSettings(false);
    final settings = File('${root.path}/settings');
    final saved = settings.readAsStringSync();
    final block = Directory('${root.path}/settings.move.tmp')..createSync();
    expect(await manager.updatePath(target.path), isNot('ok'));
    block.deleteSync();
    expect(settings.readAsStringSync(), saved);
    expectUnchanged(original);
    expect(manager.seriesNames['book'], 'series');
    expect(target.listSync(), isEmpty);
    expect(await manager.updatePath(target.path), 'ok');
  });

  test('an interrupted cleanup restores the pages it removed', () async {
    final folder = root.createTempSync('cleanup-');
    final original = page(folder, 'book/page');
    final Future<dynamic> copying = copyDirectory(folder, target);
    final copy = await copying;
    final added = page(folder, 'book/new', 'new');
    expect(copy.removeOriginals, throwsA(isA<FileSystemException>()));
    expect(original.readAsStringSync(), 'original');
    expect(added.readAsStringSync(), 'new');
  });

  test('originals that are in use roll the whole transfer back', () async {
    final original = page(source, 'a/0.png');
    final open = page(source, 'b/0.png').openSync();
    final res = await manager.updatePath(target.path);
    open.closeSync();
    expect(res, isNot('ok'));
    expectUnchanged(original);
    expect(File('${source.path}/b/0.png').readAsStringSync(), 'original');
    expect(jsonDecode(File('${root.path}/settings').readAsStringSync())[22],
        source.path);
    expect(target.listSync(), isEmpty);
    expect(await manager.updatePath(target.path), 'ok');
  }, skip: !Platform.isWindows);

  test('a library that changes during the copy is not switched', () async {
    final original = page(source, 'page');
    // Large enough for the change to happen while it is copied and verified.
    File('${source.path}/book.bin').writeAsBytesSync(Uint8List(32 << 20));
    final moving = manager.updatePath(target.path);
    while (target.listSync().isEmpty) {
      await Future.delayed(const Duration(milliseconds: 1));
    }
    manager.setSeries(['book'], 'series');
    expect(await moving, isNot('ok'));
    expectUnchanged(original);
    expect(manager.seriesNames['book'], 'series');
    expect(target.listSync(), isEmpty);
  });

  test('a transfer saves the path and opens the copied database', () async {
    page(source, 'book/ep/0.png');
    manager.setSeries(['book'], 'series');
    final other = page(target, 'other', 'keep');
    expect(await manager.updatePath(target.path), 'ok');
    expect(manager.path, target.path);
    expect(appdata.settings[22], target.path);
    expect(jsonDecode(File('${root.path}/settings').readAsStringSync())[22],
        target.path);
    expect(manager.seriesNames['book'], 'series');
    expect(File('${target.path}/book/ep/0.png').readAsStringSync(), 'original');
    expect(other.readAsStringSync(), 'keep');
    expect(source.listSync(), isEmpty);
  });

  test('switching without a transfer leaves both directories alone', () async {
    final original = page(source, 'book/0.png');
    expect(await manager.updatePath(target.path, transform: false), 'ok');
    expect(manager.path, target.path);
    expect(appdata.settings[22], target.path);
    expect(original.readAsStringSync(), 'original');
    expect(Directory('${target.path}/book').existsSync(), isFalse);
  });
}
