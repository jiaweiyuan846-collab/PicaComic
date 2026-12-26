// Cases next to those in red_team_review_test.dart.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/components/window_frame.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/pages/auth_page.dart';
import 'package:pica_comic/pages/image_favorites.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/mouse_listener.dart';

import 'sync_harness.dart';

final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

class _NoCoverItem extends DownloadingHtComic {
  _NoCoverItem(super.comic, super.whenFinish, super.whenError,
      super.updateInfo, super.id);

  @override
  String get cover => '';

  @override
  Future<Map<int, List<String>>> getLinks() async => {
        0: ['http://local/0.png'],
      };

  @override
  Stream<DownloadProgress> downloadImage(String link) async* {
    yield DownloadProgress(1, 1, link, '', Uint8List.fromList(_png));
  }
}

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
    libDir = root.createTempSync('red-fix-');
    appdata.settings[22] = libDir.path;
    await manager.init();
  });

  tearDown(() async {
    manager.dispose();
    await manager.idle;
    libDir.deleteIgnoreError(recursive: true);
  });

  File saved(String name) => File('${root.path}/images/$name')
    ..createSync(recursive: true)
    ..writeAsBytesSync(_png);

  Future<bool> isShown(WidgetTester tester, ImageFavorite favorite) async {
    await tester.pumpWidget(MaterialApp(
        home: Center(
            child: SizedBox(
                width: 200, height: 300, child: FavoriteImageTile(favorite)))));
    bool shown() => tester
        .widgetList<RawImage>(find.byType(RawImage))
        .any((image) => image.image != null);
    for (int i = 0; i < 40 && !shown(); i++) {
      await tester
          .runAsync(() => Future.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 500));
    }
    tester.takeException();
    final result = shown();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
    return result;
  }

  testWidgets('loading an old favorite keeps the file of another one',
      (tester) async {
    final file = saved('3.png');
    // Another picture than the saved one, the bytes after the end are ignored.
    final online = [..._png, 0];
    late HttpServer server;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) {
        request.response
          ..headers.contentType = ContentType('image', 'png')
          ..contentLength = online.length
          ..add(online)
          ..close();
      });
    });
    final favorite = ImageFavorite('picacg-online', '3.png', 'Online', 1, 1,
        {'url': 'http://127.0.0.1:${server.port}/3.png'});
    expect(await isShown(tester, favorite), isTrue);
    expect(file.readAsBytesSync(), _png);
    await tester.runAsync(() => server.close(force: true));
  });

  testWidgets('an old favorite without address only reads a file of its own',
      (tester) async {
    saved('4.png');
    saved('5.png');
    ImageFavorite add(String id, String name) {
      final favorite =
          ImageFavorite('picacg-$id', name, id, 1, 1, const {'url': ''});
      ImageFavoriteManager.add(favorite);
      return favorite;
    }

    final shared = add('shared', '4.png');
    add('other', '4.png');
    final single = add('single', '5.png');
    expect(await isShown(tester, shared), isFalse,
        reason: 'it could be the page of the other comic');
    expect(await isShown(tester, single), isTrue);
  });

  test('a comic without a cover address is downloaded', () async {
    final done = Completer<bool>();
    final item = _NoCoverItem(
        const HtComicInfo('201', '', 'NoCover', 'cat', 1, {}, '', 'u', '', 0,
            []),
        () => done.isCompleted ? null : done.complete(true),
        () => done.isCompleted ? null : done.complete(false),
        () async {},
        'Ht201');
    manager.downloading.addLast(item);
    item.start();
    expect(await done.future.timeout(const Duration(seconds: 20)), isTrue);
    expect(
        Directory(item.path).listSync().map((e) => e.name), contains('0.png'));
    expect(File('${item.path}/cover.jpg').existsSync(), isFalse);
    manager.downloading.clear();
  });

  test('comics whose names only differ in dots at the end stay apart',
      () async {
    final comics = <ExportComicData>[];
    for (final (i, name) in ['Story', 'Story...', '...'].indexed) {
      Directory('${libDir.path}/$i').createSync();
      File('${libDir.path}/$i/0.png').writeAsBytesSync(_png);
      comics.add(ExportComicData('$i', libDir.path, name, null, '$i'));
    }
    expect(await runningExportComics(comics), isTrue);
    final target = root.createTempSync('stories-');
    await unpackZip('${libDir.path}/comics.zip', target.path);
    expect(target.listSync().map((e) => e.name).toSet(),
        {'Story', '(1)Story', 'Comic 3'});
  });

  test('a comic is not exported when a page can not be read', () async {
    Directory('${libDir.path}/locked').createSync();
    File('${libDir.path}/locked/0.png').writeAsBytesSync(_png);
    final old = File('${libDir.path}/comics.zip')..writeAsStringSync('old');
    final page =
        File('${libDir.path}/locked/0.png').openSync(mode: FileMode.append);
    page.lockSync(FileLock.exclusive);
    final ok = await runningExportComics(
        [ExportComicData('l', libDir.path, 'Locked', null, 'locked')]);
    page.unlockSync();
    page.closeSync();
    expect(ok, isFalse);
    expect(exportMessage, contains('Locked/0.png'));
    expect(old.readAsStringSync(), 'old');
  }, skip: !Platform.isWindows); // Other systems do not enforce locks.

  Future<void> settle(WidgetTester tester) async {
    for (int i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
  }

  /// Esc calls the same function.
  Future<void> back(WidgetTester tester) async {
    mouseSideButtonCallback();
    await settle(tester);
  }

  testWidgets('Esc and the side button only close what may be closed',
      (tester) async {
    await tester.pumpWidget(
        MaterialApp(navigatorKey: App.navigatorKey, home: const Scaffold()));
    final spinner = find.byType(CircularProgressIndicator);

    showLoadingDialog(App.globalContext!,
        barrierDismissible: false, message: '', cancelButtonText: 'x');
    await settle(tester);
    expect(spinner, findsOneWidget);
    await back(tester);
    expect(spinner, findsNothing);

    showPopUpWidget(App.globalContext!, const Text('popup'));
    await settle(tester);
    expect(find.text('popup'), findsOneWidget);
    await back(tester);
    expect(find.text('popup'), findsNothing);

    final dialog = showLoadingDialog(App.globalContext!,
        allowCancel: false, barrierDismissible: false);
    await settle(tester);
    await back(tester);
    expect(spinner, findsOneWidget, reason: 'the task is still running');
    dialog.close();
    await settle(tester);
    expect(spinner, findsNothing);
  });

  Future<void> pumpWindow(WidgetTester tester, Widget home) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'), (call) async => false);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (context, child) => WindowFrame(child!),
        home: home));
    await settle(tester);
  }

  bool sideBarIsOpen(WidgetTester tester) =>
      tester.getTopLeft(find.byIcon(Icons.settings)).dx >= 0;

  Future<bool> opensSideBar(WidgetTester tester) async {
    await tester.tapAt(const Offset(20, 18));
    await settle(tester);
    return sideBarIsOpen(tester);
  }

  for (final first in [true, false]) {
    testWidgets(
        first
            ? 'the app lock can not be skipped when the app is started'
            : 'the app lock can not be skipped when coming back to the app',
        (tester) async {
      AuthPage.initial = first;
      addTearDown(() {
        AuthPage.initial = true;
        AuthPage.lock = false;
      });
      final answer = Completer<bool>();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/local_auth'),
          (call) => answer.future);
      await pumpWindow(tester, first ? const AuthPage() : const Scaffold());
      if (!first) {
        expect(await opensSideBar(tester), isTrue);
        App.globalTo(() => const AuthPage());
        await settle(tester);
        expect(sideBarIsOpen(tester), isFalse);
      }
      expect(find.byType(AuthPage), findsOneWidget);
      await back(tester);
      expect(find.byType(AuthPage), findsOneWidget);
      expect(await opensSideBar(tester), isFalse);

      if (first) {
        App.offAll(() => const Scaffold()); // Instead of the main page.
      } else {
        await tester.tapAt(const Offset(400, 300));
        answer.complete(true);
      }
      await settle(tester);
      expect(find.byType(AuthPage), findsNothing);
      expect(await opensSideBar(tester), isTrue);
    }, skip: !Platform.isWindows); // The menu button is elsewhere on macOS.
  }

  testWidgets('the side bar stays closed while a waiting dialog is open',
      (tester) async {
    await pumpWindow(tester, const Scaffold());
    showLoadingDialog(App.globalContext!,
        allowCancel: false, barrierDismissible: false);
    await settle(tester);
    expect(await opensSideBar(tester), isFalse);
    // As after clearing all data, nobody closes the dialog.
    App.offAll(() => const Scaffold());
    await settle(tester);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(await opensSideBar(tester), isTrue);
  }, skip: !Platform.isWindows); // The menu button is elsewhere on macOS.
}
