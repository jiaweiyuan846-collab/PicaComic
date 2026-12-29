// The app lock appears while a task runs that closes its page at the end.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/accounts_page.dart';
import 'package:pica_comic/pages/auth_page.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';

import 'sync_harness.dart';

void main() {
  late Directory root;
  late Completer<bool> answer;
  final lock = find.byType(AuthPage);

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
  });

  Future<void> settle(WidgetTester tester) async {
    for (int i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
  }

  Future<void> start(WidgetTester tester) async {
    answer = Completer();
    addTearDown(() {
      AuthPage.initial = true;
      AuthPage.lock = false;
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/local_auth'),
        (call) => answer.future);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold(body: Text('main'))));
    App.globalTo(() => const Scaffold(body: Text('settings')));
    await settle(tester);
  }

  /// As in main.dart.
  void lockApp() {
    AuthPage.initial = false;
    AuthPage.lock = true;
    App.to(App.globalContext!, () => const AuthPage());
  }

  /// The lock is closed by the user, and only then.
  Future<void> unlock(WidgetTester tester, String page) async {
    expect(lock, findsOneWidget);
    expect(AuthPage.lock, isTrue);
    expect(find.text(page), findsNothing);
    await tester.tap(lock);
    answer.complete(true);
    await settle(tester);
    expect(lock, findsNothing);
    expect(AuthPage.lock, isFalse);
    expect(find.text(page), findsOneWidget);
  }

  testWidgets('a platform authentication error keeps the lock retryable',
      (tester) async {
    await start(tester);
    var attempts = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/local_auth'), (call) async {
      if (++attempts == 1) throw PlatformException(code: 'not_available');
      return answer.future;
    });
    AuthPage.show();
    await settle(tester);
    if (attempts == 0) {
      await tester.tap(lock);
      await settle(tester);
    }
    expect(tester.takeException(), isNull);
    expect(attempts, 1);
    await unlock(tester, 'settings');
    expect(attempts, 2);
  });

  testWidgets('the startup lock survives replacement before authentication',
      (tester) async {
    final route = AuthPage.prepareLock(atStartup: true);
    addTearDown(() {
      OverlayWidget.lockScreen.value = null;
      AuthPage.initial = true;
      AuthPage.lock = false;
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/local_auth'),
        (call) async => false);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        onGenerateInitialRoutes: (_) => [route],
        onGenerateRoute: (_) => MaterialPageRoute(
            builder: (_) => const Scaffold(body: Text('home')))));
    App.offAll(() => const Scaffold(body: Text('late')));
    await settle(tester);
    expect(AuthPage.lock, isTrue);
    expect(lock, findsOneWidget);
    expect(find.text('late'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final replace in [false, true]) {
    testWidgets('the root lock covers late navigation (replace=$replace)',
        (tester) async {
      answer = Completer();
      addTearDown(() {
        AuthPage.initial = true;
        AuthPage.lock = false;
      });
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/local_auth'),
          (call) => answer.future);
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (_, child) => OverlayWidget(child!),
          home: const Scaffold(body: Text('main'))));
      AuthPage.show();
      if (replace) {
        await settle(tester);
        App.globalOff(() => const Scaffold(body: Text('late')));
      } else {
        App.globalTo(() => const Scaffold(body: Text('late')));
      }
      await settle(tester);
      expect(AuthPage.lock, isTrue);
      expect(find.text('late'), findsNothing);
      showDialog<void>(
          context: App.globalContext!,
          builder: (_) => const AlertDialog(content: Text('private')));
      showToast(message: 'notice');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('private'), findsNothing);
      expect(find.text('notice'), findsNothing);
      await unlock(tester, 'private');
      App.globalBack();
      await settle(tester);
      expect(find.text('late'), findsOneWidget);
      App.globalBack();
      await settle(tester);
      expect(find.text('main'), findsOneWidget);
    });
  }

  testWidgets('a sync that ends closes its form and not the lock',
      (tester) async {
    final server = FakeWebdav();
    var arrived = false, released = false;
    await tester.runAsync(server.start);
    resetSync();
    server.files['/200.picadata'] = [1, 2, 3];
    Webdav.importer = (path) async {
      arrived = true;
      await until(() => released);
      return true;
    };
    appdata.settings[45] = server.config;
    await start(tester);
    syncDataSettings(App.globalContext!);
    await settle(tester);
    await tester.tap(find.byType(Radio<int>).last);
    await settle(tester);
    final submit = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, '提交'))
        .onPressed!;
    await tester.runAsync(() async {
      submit();
      await until(() => arrived);
    });
    await settle(tester);
    lockApp();
    await settle(tester);
    await tester.runAsync(() async {
      released = true;
      await Webdav.idle;
      await Future.delayed(const Duration(milliseconds: 100));
    });
    await settle(tester);
    expect(find.text('Webdav', skipOffstage: false), findsNothing);
    expect(BlockingDialogScope.openCount.value, 1, reason: 'only the lock');
    await unlock(tester, 'settings');
    await tester.runAsync(server.stop);
    Webdav.importer = null;
    appdata.settings[45] = '';
    resetSync();
  });

  testWidgets('a login that ends closes its page and not the lock',
      (tester) async {
    final login = Completer<Res<bool>>();
    ComicSource.sources = [
      ComicSource.named(
        name: 'Source',
        key: 'source',
        filePath: '${root.path}/source.js',
        account: AccountConfig((_, __) => login.future, null, null, () {}),
      )
    ];
    addTearDown(() => ComicSource.sources = []);
    await start(tester);
    App.globalTo(() => const AccountsPage());
    await settle(tester);
    await tester.tap(find.text('登录'));
    await settle(tester);
    await tester.enterText(find.byType(TextField).first, 'name');
    await tester.enterText(find.byType(TextField).last, 'password');
    await tester.tap(find.text('继续'));
    await tester.pump();
    lockApp();
    await settle(tester);
    login.complete(const Res(true));
    await settle(tester);
    expect(find.byType(TextField, skipOffstage: false), findsNothing);
    await unlock(tester, '账号管理');
  });

  testWidgets('moving the downloads closes its dialog and not the lock',
      (tester) async {
    final manager = DownloadManager();
    final from = createLibrary(), to = createLibrary();
    await tester.runAsync(() async {
      appdata.settings[22] = from.path;
      await manager.init();
    });
    await start(tester);
    showDialog(
        context: App.globalContext!,
        builder: (context) => const SetDownloadFolderDialog());
    await settle(tester);
    await tester.enterText(find.byType(TextField), to.path);
    final submit = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, '提交'))
        .onPressed!;
    await tester.runAsync(() async {
      submit();
      lockApp();
    });
    await settle(tester);
    await tester.runAsync(() => until(() => manager.path == to.path));
    await tester.runAsync(
        () => Future.delayed(const Duration(milliseconds: 200)));
    await settle(tester);
    expect(find.byType(SetDownloadFolderDialog, skipOffstage: false),
        findsNothing);
    await unlock(tester, 'settings');
    await tester.runAsync(() async {
      manager.dispose();
      await deleteLibraries();
      appdata.settings[22] = '';
    });
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('the page below the lock is only closed once per task',
      (tester) async {
    await start(tester);
    App.globalTo(() => const Scaffold(body: Text('form')));
    await settle(tester);
    // In the background nothing is built.
    AuthPage.show();
    App.globalBack();
    await settle(tester);
    expect(find.text('form', skipOffstage: false), findsNothing);
    expect(find.text('settings', skipOffstage: false), findsOneWidget);
    // The last page always stays.
    App.globalBack();
    App.globalBack();
    App.navigatorKey.currentState!.pop();
    await settle(tester);
    expect(find.text('settings', skipOffstage: false), findsNothing);
    await unlock(tester, 'main');
  });

  testWidgets('the lock at the start stays, and can appear again when all '
      'pages were replaced', (tester) async {
    await start(tester);
    App.offAll(() => const AuthPage());
    await settle(tester);
    App.globalBack();
    App.navigatorKey.currentState!.pop();
    await settle(tester);
    expect(lock, findsOneWidget);
    App.offAll(() => const Scaffold(body: Text('welcome')));
    await settle(tester);
    expect(lock, findsNothing);
    expect(AuthPage.lock, isFalse);
  });
}
