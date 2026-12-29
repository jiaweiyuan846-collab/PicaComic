import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_harness.dart';

void main() {
  final manager = DownloadManager();
  late Directory root;
  late Directory scratch;

  setUpAll(() async {
    root = await initTestApp();
    SingleInstanceCookieJar('${root.path}/cookies.db');
    Directory('${root.path}/comic_source').createSync();
    appdata.settings[82] = '000000000000';
    await JsEngine().init();
    await HistoryManager().init();
    await LocalFavoritesManager().init();
  });

  Future<void> openLibrary() async {
    manager.dispose();
    await manager.idle;
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  }

  setUp(() async {
    resetSync();
    appdata.settings[45] = '';
    scratch = root.createTempSync('recovery-');
    await openLibrary();
  });

  tearDown(() async {
    await Webdav.idle;
    manager.dispose();
    await manager.idle;
    await deleteLibraries();
    scratch.deleteSync(recursive: true);
  });

  File page(String folder, [int i = 0]) => File('${manager.path}/$folder/$i.png');

  void record(String name, [String? folder]) {
    folder ??= name;
    page(folder).parent.createSync(recursive: true);
    page(folder).writeAsBytesSync([...png, 0]);
    final db = sqlite3.open('${manager.path}/download.db');
    try {
      final data = jsonEncode({
        'comicSize': 1.0, 'downloadedEps': [0], 'chapters': null,
        'id': 'src-$name', 'name': name, 'subTitle': '', 'tags': [],
        'sourceKey': 'src', 'sourceName': 'Source', 'cover': '', 'comicId': name,
      });
      db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)',
          ['src-$name', name, '', 1700000000000, folder, 1.0, data]);
    } finally {
      db.dispose();
    }
  }

  Map<String, dynamic> task(String id, String folder) => {
    'id': 'Ht$id', 'type': 4, 'directory': folder, 'index': 0,
    '_downloadedNum': 0, '_downloadingEp': 0, 'links': {'0': ['page']},
    'comic': HtComicInfo(id, '', folder, 'cat', 1, const {}, '', 'u', '', 0, const []).toJson(),
  };

  Future<String> package(List<Map<String, dynamic>> tasks,
      {bool full = false, bool lower = false, String? source}) async {
    if (full) record('remote');
    final path = await exportDataToFile(true, '${scratch.path}/source.picadata');
    final bytes = await repackZip(scratch, File(path).readAsBytesSync(), (dir) {
      final library = Directory('${dir.path}/download');
      final queue = File('${library.path}/newDownload.json');
      queue.writeAsStringSync(jsonEncode({'downloading': tasks}));
      if (lower) {
        final temp = queue.renameSync('${library.path}/pending');
        temp.renameSync('${library.path}/newdownload.json');
      }
      for (final job in tasks) {
        final folder = job['directory'];
        if (folder != null) {
          File('${library.path}/$folder/0.png')
            ..createSync(recursive: true)
            ..writeAsBytesSync(png);
        }
      }
      if (source != null) {
        File('${dir.path}/comic_source/fixture.js')
          ..createSync(recursive: true)
          ..writeAsStringSync(source);
      }
    });
    File(path).writeAsBytesSync(bytes);
    await openLibrary();
    record('local');
    return path;
  }

  test('R01 lowercase queue never replaces the completed library', () async {
    final path = await package([task('1', 'partial')], lower: true);
    await importBackup(path, manual: true);
    expect(manager.isExists('src-local'), isTrue);
    expect(page('local').readAsBytesSync(), [...png, 0]);
  });
}
