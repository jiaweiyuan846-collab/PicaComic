// Red-team review of the first batch.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/pages/image_favorites.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/save_image.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_harness.dart';

final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

void main() {
  late Directory root;
  late Directory libDir;
  final manager = DownloadManager();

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
  });

  setUp(() async {
    manager.dispose();
    await manager.idle;
    libDir = root.createTempSync('red-lib-');
    appdata.settings[22] = libDir.path;
    await manager.init();
  });

  tearDown(() async {
    manager.dispose();
    await manager.idle;
    libDir.deleteIgnoreError(recursive: true);
  });

  void addComic(String id, int pages) {
    Directory('${libDir.path}/$id').createSync();
    for (int i = 0; i < pages; i++) {
      File('${libDir.path}/$id/$i.png').writeAsBytesSync(_png);
    }
    final item = DownloadedHtComic(
        HtComicInfo(id, '', id, 'cat', pages, const {}, '', 'u', '', 0,
            const []),
        1,
        pages);
    final db = sqlite3.open('${libDir.path}/download.db');
    db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)',
        ['Ht$id', id, '', 1, id, 1.0, jsonEncode(item.toJson())]);
    db.dispose();
  }

  /// Whether every page of the backup can be restored.
  Future<bool> usable(File backup) async {
    final target = root.createTempSync('red-check-');
    await unpackZip(backup.path, target.path);
    try {
      return await DownloadManager.checkLibrary(
          Directory('${target.path}/download'));
    } on IncompleteLibrary {
      return false;
    }
  }

  for (final back in [false, true]) {
    testWidgets(
        back
            ? 'the waiting dialog of an export stays after the back button'
            : 'baseline: a tap outside does not close the waiting dialog',
        (tester) async {
      late BuildContext context;
      await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
        context = c;
        return const Scaffold();
      })));
      // As in exportDataSetting, importDataSetting and clearUserData.
      final dialog = showLoadingDialog(context,
          allowCancel: false, barrierDismissible: false);
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      if (back) {
        await tester.binding.handlePopRoute();
      } else {
        await tester.tapAt(const Offset(5, 5));
      }
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(CircularProgressIndicator), findsOneWidget,
          reason: 'export or import is still running');
      dialog.close();
      await tester.pump(const Duration(seconds: 1));
    });
  }

  for (final locked in [false, true]) {
    test(
        locked
            ? 'an export that could not read a page keeps the previous backup'
            : 'baseline: an export of readable pages replaces the backup',
        () async {
      addComic('book', 3);
      final out = File('${root.path}/backup-$locked.picadata');
      await exportDataToFile(true, out.path);
      expect(await usable(out), isTrue);

      // Another program has the page open, or the disk can not read it.
      final page =
          File('${libDir.path}/book/1.png').openSync(mode: FileMode.append);
      if (locked) page.lockSync(FileLock.exclusive);
      Object? error;
      try {
        await exportDataToFile(true, out.path);
      } catch (e) {
        error = e;
      }
      if (locked) page.unlockSync();
      page.closeSync();

      expect(await usable(out), isTrue,
          reason: 'the export ended with ${error ?? 'success'}, and the only '
              'complete backup was replaced');
    }, skip: !Platform.isWindows); // Other systems do not enforce locks.
  }

  testWidgets('a favorite image of a downloaded chapter is shown',
      (tester) async {
    late String saved;
    await tester.runAsync(() async {
      final page = File('${libDir.path}/0.png')..writeAsBytesSync(_png);
      saved = (await persistentCurrentImage(page, 'owner'))
          .split(RegExp(r'[/\\]'))
          .last;
    });
    expect(File('${root.path}/images/$saved').readAsBytesSync(), _png);

    // As in tool_bar.dart, the pages of downloaded chapters have no address.
    final favorite =
        ImageFavorite('picacg-book', saved, 'Book', 1, 1, const {'url': ''});
    await tester.pumpWidget(MaterialApp(
        home: Center(
            child: SizedBox(
                width: 200, height: 300, child: FavoriteImageTile(favorite)))));
    bool shown() => tester
        .widgetList<RawImage>(find.byType(RawImage))
        .any((image) => image.image != null);
    for (int i = 0; i < 40 && !shown(); i++) {
      await tester.runAsync(
          () => Future.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 500));
    }
    tester.takeException();
    expect(shown(), isTrue,
        reason: 'the image was saved, but the page of favorites does not read it');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
  });
}
