// A backup that this device could not read is not a damaged backup.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/device_error.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/zip_check.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'sync_harness.dart';

/// The first read of the unpacked app data fails.
final class _FailOnce extends IOOverrides {
  _FailOnce({this.disappear = false});

  final bool disappear;
  bool failed = false;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (failed || !path.contains('import_staging') || !path.endsWith('/appdata')) {
      return file;
    }
    return _BrokenFile(file, () => failed = true, disappear: disappear);
  }
}

int _crc32(List<int> data) {
  int crc = 0xffffffff;
  for (final byte in data) {
    crc ^= byte;
    for (int i = 0; i < 8; i++) {
      crc = crc.isOdd ? 0xedb88320 ^ (crc >> 1) : crc >> 1;
    }
  }
  return crc ^ 0xffffffff;
}

/// A zip with uncompressed files.
Uint8List _zip(List<(String, String)> files) {
  final body = BytesBuilder(), directory = BytesBuilder();
  Uint8List header(int length, Map<int, int> values) {
    final data = ByteData(length);
    values.forEach((at, value) => value > 0xffff || at == 0
        ? data.setUint32(at, value, Endian.little)
        : data.setUint16(at, value, Endian.little));
    return data.buffer.asUint8List();
  }

  for (final (name, text) in files) {
    final nameBytes = utf8.encode(name), content = utf8.encode(text);
    final crc = _crc32(content), size = content.length;
    final offset = body.length;
    body
      ..add(header(30, {
        0: 0x04034b50, 4: 20, 14: crc, 18: size, 22: size, //
        26: nameBytes.length
      }))
      ..add(nameBytes)
      ..add(content);
    directory
      ..add(header(46, {
        0: 0x02014b50, 4: 20, 6: 20, 16: crc, 20: size, 24: size, //
        28: nameBytes.length, 42: offset
      }))
      ..add(nameBytes);
  }
  final start = body.length;
  body
    ..add(directory.toBytes())
    ..add(header(22, {
      0: 0x06054b50, 8: files.length, 10: files.length, //
      12: directory.length, 16: start
    }));
  return body.toBytes();
}

class _BrokenFile implements File {
  final File file;
  final void Function() onRead;
  final bool disappear;

  _BrokenFile(this.file, this.onRead, {this.disappear = false});

  Never _fail() {
    onRead();
    if (disappear) {
      final saved = file.renameSync('$path.hold');
      try {
        file.readAsBytesSync();
        throw StateError('expected read failure');
      } finally {
        saved.renameSync(path);
      }
    }
    throw FileSystemException('The disk did not answer', path);
  }

  @override
  String get path => file.path;

  @override
  bool existsSync() => file.existsSync();

  @override
  String readAsStringSync({Encoding encoding = utf8}) => _fail();

  @override
  Uint8List readAsBytesSync() => _fail();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// In an isolate like in the app, zip_flutter crashes the process otherwise.
Future<void> _extract(String zip, String target) =>
    Isolate.run(() => extractZip(zip, target));

/// Flip bit 0 of the first central-directory entry's general purpose bit flag.
Uint8List _flipCentralFlag(Uint8List zip) {
  final bytes = Uint8List.fromList(zip);
  final view = ByteData.sublistView(bytes);
  final central = view.getUint32(bytes.length - 6, Endian.little);
  bytes[central + 8] ^= 1;
  return bytes;
}

/// Mutate a local-header byte in the first entry of a zip.
Uint8List _flipLocalByte(Uint8List zip, int offset, int mask) {
  final bytes = Uint8List.fromList(zip);
  bytes[offset] ^= mask;
  return bytes;
}

void main() {
  late Directory root;
  late ExtendedFakeWebdav server;
  late Uint8List older, newer;

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
    SingleInstanceCookieJar('${root.path}/cookies.db');
    Directory('${root.path}/comic_source').createSync(recursive: true);
    appdata.settings[82] = '000000000000';
    try {
      await JsEngine().init();
    } catch (_) {}
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    Future<Uint8List> backup(String version, String mode) async {
      appdata.settings[9] = mode;
      appdata.settings[46] = version;
      final path =
          await exportDataToFile(false, '${root.path}/$version.picadata');
      return File(path).readAsBytesSync();
    }

    older = await backup('100', '1');
    newer = await backup('200', '2');
  });

  setUp(() async {
    server = ExtendedFakeWebdav();
    await server.start();
    resetSync();
    appdata.settings[45] = server.config;
    appdata.settings[46] = '300';
    appdata.settings[9] = '3';
    await appdata.updateSettings(false);
    server.files
      ..['/100.picadata'] = older
      ..['/200.picadata'] = newer;
  });

  tearDown(() async {
    appdata.settings[45] = '';
    await Webdav.idle;
    await server.stop();
    resetSync();
  });

  List saved() =>
      jsonDecode(File('${root.path}/settings').readAsStringSync()) as List;

  group('restoring from the cloud', skip: zipMissing, () {
    test('one failed read does not bring back an older backup', () async {
      final fault = _FailOnce();
      final ok = await IOOverrides.runWithIOOverrides(
          () => Webdav.downloadData(server.config), fault);
      expect(fault.failed, isTrue);
      expect(ok, isFalse);
      expect(Webdav.problem, isNot(contains('损坏')));
      expect((appdata.settings[46], appdata.settings[9]), ('300', '3'));
      expect((saved()[46], saved()[9]), ('300', '3'));
      expect(server.requests, isNot(contains('GET /100.picadata')));

      // The backup was fine.
      expect(await Webdav.downloadData(server.config), isTrue);
      expect(appdata.settings[46], '200');
    });

    test('temporary missing appdata after unpack does not bring back an older backup',
        () async {
      final fault = _FailOnce(disappear: true);
      final ok = await IOOverrides.runWithIOOverrides(
          () => Webdav.downloadData(server.config), fault);
      expect(fault.failed, isTrue);
      expect(ok, isFalse);
      expect(Webdav.problem, isNot(contains('损坏')));
      expect((appdata.settings[46], appdata.settings[9]), ('300', '3'));
      expect((saved()[46], saved()[9]), ('300', '3'));
      expect(server.requests, isNot(contains('GET /100.picadata')));

      // Retrying without the transient fault succeeds with the newer backup.
      expect(await Webdav.downloadData(server.config), isTrue);
      expect(appdata.settings[46], '200');
    });

    test('a backup with a mismatched central flag still restores the intact backup',
        () async {
      server.files['/200.picadata'] = _flipCentralFlag(newer);
      expect(await Webdav.downloadData(server.config), isTrue);
      expect((appdata.settings[46], appdata.settings[9]), ('200', '2'));
      expect((saved()[46], saved()[9]), ('200', '2'));
      expect(server.requests, isNot(contains('GET /100.picadata')));
    });

    for (final (name, offset, mask) in [
      ('localMethod', 8, 8),
      ('localCRC', 14, 1),
      ('localSize', 22, 1),
      ('localNameLength', 26, 1),
    ]) {
      test('a backup with perturbed $name does not get stuck', () async {
        server.files['/200.picadata'] = _flipLocalByte(newer, offset, mask);
        expect(await Webdav.downloadData(server.config), isTrue);
        expect(appdata.settings[46], anyOf('100', '200'));
      });
    }

    final damages = <String, Future<Uint8List> Function()>{
      'without app data': () => repackZip(root, newer,
          (folder) => File('${folder.path}/appdata').deleteSync()),
      for (final MapEntry(key: name, value: data) in <String, List<int>>{
        'whose app data is not UTF-8': [0x7b, 0xff, 0xfe, 0x7d],
        'whose app data is not JSON': utf8.encode('{"settings": ['),
        'whose app data has other types': utf8.encode(
            '{"settings": ["1"], "firstUse": [], "favoriteTags": 1}'),
      }.entries)
        name: () => repackZip(root, newer,
            (folder) => File('${folder.path}/appdata').writeAsBytesSync(data)),
      for (final name in ['history.db', 'local_favorite.db', 'cookies.db'])
        'whose $name is no database': () => repackZip(
            root,
            newer,
            (folder) => File('${folder.path}/$name')
                .writeAsBytesSync(List.filled(5000, 7))),
      'without the history table': () => repackZip(
          root,
          newer,
          (folder) => File('${folder.path}/history.db')
              .writeAsBytesSync(otherDatabaseBytes(root))),
      'with changed content': () async =>
          corruptZipEntryPayload(newer, 'history.db'),
      'whose app data is a folder': () async =>
          _zip([('download/a.txt', 'a'), ('appdata/b.txt', 'b')]),
      'whose download is a file and app data is a folder': () async =>
          _zip([('download', 'a'), ('appdata/a', 'b')]),
      if (Platform.isWindows) ...{
        'with an impossible file name': () async => _zip([('im?possible', 'a')]),
        'with trailing dot name collision': () async =>
            _zip([('a.', 'a'), ('a', 'b')]),
      },
      'with two files of one name': () async =>
          _zip([('appdata', '{"a":1}'), ('appdata', '{"a":2}')]),
      'with a path outside': () async => _zip([('../appdata', '{}')]),
      'that was cut off': () async =>
          Uint8List.sublistView(newer, 0, newer.length ~/ 2),
    };
    for (final MapEntry(key: name, value: damage) in damages.entries) {
      test('a backup $name is replaced by the previous one', () async {
        server.files['/200.picadata'] = await damage();
        expect(await Webdav.downloadData(server.config), isTrue);
        expect((appdata.settings[46], appdata.settings[9]), ('100', '1'));
        expect(Webdav.problem, contains('较早的一份'));
      });
    }

    test('a file is not called damaged when this device failed', () async {
      FileSelectorPlatform.instance = TestFilePicker(
          (File('${root.path}/manual.picadata')..writeAsBytesSync(newer)).path);
      final fault = _FailOnce();
      expect(await IOOverrides.runWithIOOverrides(importData, fault), isFalse);
      expect(fault.failed, isTrue);
      expect(importMessage, contains('本机读写文件失败'));
      expect(appdata.settings[46], '300');
    }, skip: !(Platform.isWindows || Platform.isLinux || Platform.isMacOS));

    test('legacy backup layout with a custom download folder still imports',
        () async {
      final manager = DownloadManager();
      appdata.settings[22] = createLibrary().path;
      await manager.init();
      addTearDown(() async {
        manager.dispose();
        await deleteLibraries();
      });

      final legacy = await repackZip(root, newer, (folder) {
        final legacyDownloads = Directory('${folder.path}/legacy_downloads')
          ..createSync();
        final db = sqlite3.open('${legacyDownloads.path}/download.db');
        try {
          db.execute('''
            create table download (
              id text primary key,
              title text,
              subtitle text,
              time int,
              directory text,
              size int,
              json text
            )
          ''');
          db.execute('insert into download values (?,?,?,?,?,?,?)', [
            'src-legacy',
            'Legacy',
            '',
            0,
            'Legacy',
            1,
            jsonEncode({
              'comicSize': 1.0,
              'downloadedEps': [0],
              'chapters': null,
              'id': 'src-legacy',
              'name': 'Legacy',
              'subTitle': '',
              'tags': <String>[],
              'sourceKey': 'src',
              'sourceName': 'Source',
              'cover': '',
              'comicId': 'legacy',
            }),
          ]);
        } finally {
          db.dispose();
        }
        File('${legacyDownloads.path}/Legacy/0.png')
          ..createSync(recursive: true)
          ..writeAsBytesSync(png);
      });
      final legacyFile = File('${root.path}/legacy.picadata')
        ..writeAsBytesSync(legacy);
      await importBackup(legacyFile.path, manual: true);
      expect(appdata.settings[46], '200');
      expect(manager.isExists('src-legacy'), isTrue);
      expect(manager.getImage('src-legacy', 0, 0).readAsBytesSync(), png);
    });
  });

  test('a zip that can not be saved here is not damaged', () async {
    final zip = File('${root.path}/fine.zip')..writeAsBytesSync(newer);
    final target = root.createTempSync('blocked-');
    // The file can not be created.
    Directory('${target.path}/appdata').createSync();
    await expectLater(_extract(zip.path, target.path),
        throwsA(isA<FileSystemException>()));
    // Also when zip_flutter itself fails and the fallback unpacker runs.
    zip.writeAsBytesSync(_flipCentralFlag(newer));
    await expectLater(_extract(zip.path, target.path),
        throwsA(isA<FileSystemException>()));
    zip.writeAsBytesSync(corruptZipEntryPayload(newer, 'history.db'));
    await expectLater(_extract(zip.path, target.path), throwsFormatException);
    zip.writeAsBytesSync(
        _flipCentralFlag(corruptZipEntryPayload(newer, 'history.db')));
    await expectLater(_extract(zip.path, target.path), throwsFormatException);
  }, skip: zipMissing);

  test('fallback unpacker streams large files without corruption', () async {
    final work = root.createTempSync('large-zip-');
    addTearDown(() => work.deleteSync(recursive: true));
    // 3 MiB payload spans many 256 KiB streaming chunks.
    final payload = Uint8List(3 * 1024 * 1024);
    for (int i = 0; i < payload.length; i++) {
      payload[i] = (i * 31 + (i >> 8)) & 0xff;
    }
    final src = File('${work.path}/big.bin')..writeAsBytesSync(payload);
    final rawZip = File('${work.path}/raw.zip');
    final z = ZipFile.open(rawZip.path);
    z.addFile('nested/big.bin', src.path);
    z.close();
    final fallbackZip = File('${work.path}/fallback.zip')
      ..writeAsBytesSync(_flipCentralFlag(rawZip.readAsBytesSync()));

    final out = Directory('${work.path}/out');
    await _extract(fallbackZip.path, out.path);
    final extracted = File('${out.path}/nested/big.bin');
    expect(extracted.existsSync(), isTrue);
    expect(extracted.lengthSync(), payload.length);
    expect(extracted.readAsBytesSync(), payload);
  }, skip: zipMissing);

  test('fallback unpacker still rejects bad names as damaged', () async {
    final work = root.createTempSync('bad-fallback-');
    addTearDown(() => work.deleteSync(recursive: true));
    final badZip = File('${work.path}/bad.zip')
      ..writeAsBytesSync(_flipCentralFlag(_zip([
        ('a', 'first'),
        ('a', 'second'),
      ])));
    await expectLater(_extract(badZip.path, '${work.path}/out'),
        throwsFormatException);
  }, skip: zipMissing);

  final anyCase = Platform.isWindows || Platform.isMacOS;
  for (final (names, damaged) in [
    (['a/b', 'a/c'], false),
    (['a/', 'a/', 'a/b'], false),
    (['a', 'a'], true),
    (['a/b', 'A/b'], anyCase),
    (['a/B', 'a/b'], anyCase),
    (['a', 'a/b'], true),
    (['a/b', 'a'], true),
    (['a/', 'a'], true),
    (['a?b'], Platform.isWindows),
    (['a:b'], Platform.isWindows),
    (['nul'], Platform.isWindows),
    (['a.', 'a'], Platform.isWindows),
    (['a' * 256], true),
    (['../a'], true),
    (['b/../../a'], true),
    (['/a'], true),
    ([r'..\a'], Platform.isWindows),
  ]) {
    final label = names.map((e) => e.length > 99 ? 'a long name' : e).join(', ');
    test('a zip with $label is ${damaged ? '' : 'not '}damaged', () async {
      final folder = root.createTempSync('names-').path;
      File('$folder/a.zip').writeAsBytesSync(_zip([
        for (final (i, name) in names.indexed)
          (name, name.endsWith('/') ? '' : 'file $i')
      ]));
      final result = _extract('$folder/a.zip', '$folder/x/out');
      await expectLater(result, damaged ? throwsFormatException : completes);
      expect(File('$folder/x/a').existsSync(), isFalse);
    }, skip: zipMissing);
  }

  test('errors of SQLite are told apart', () {
    void read(int code) => readContent(() => throw SqliteException(code, ''));
    // Extended codes too: IOERR_READ, BUSY_SNAPSHOT.
    for (final code in [5, 6, 7, 8, 10, 13, 14, 266, 517]) {
      expect(() => read(code), throwsA(isA<SqliteException>()));
    }
    for (final code in [1, 11, 26, 267]) {
      expect(() => read(code), throwsFormatException);
    }
  });
}
