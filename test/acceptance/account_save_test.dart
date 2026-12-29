import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/accounts_page.dart';

import 'sync_harness.dart';

class _Source extends ComicSource {
  _Source(AccountConfig config, {String key = 'fake'})
      : super.named(
            name: 'Example',
            key: key,
            filePath: key == 'fake' ? '' : 'built-in',
            account: config);

  Map<String, dynamic>? written;
  int saves = 0;
  bool blocked = false;
  Completer<void>? pending;

  @override
  Future<void> saveData() async {
    saves++;
    await pending?.future;
    if (blocked) throw StateError('disk');
    written = Map.of(data);
  }
}

void main() {
  late _Source source;
  int attempts = 0;
  bool accepted = true;

  setUpAll(() async {
    await initTestApp();
  });
  setUp(() {
    attempts = 0;
    accepted = true;
    source = _Source(AccountConfig.named(
        login: (_, __) async {
          attempts++;
          if (!accepted) return const Res(false);
          // Model a provider that commits the sign-in before reporting success.
          final previous = Map.of(source.data);
          source.data['account'] = ['a', 'b'];
          try {
            await source.saveData();
            return const Res(true);
          } catch (_) {
            source.data = previous;
            return const Res.error('登录失败');
          }
        },
        logout: () {}));
  });
  tearDown(() => ComicSource.sources = []);

  Future<void> open(WidgetTester tester, [ComicSource? provider]) async {
    ComicSource.sources = [provider ?? source];
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const AccountsPage()));
  }

  Future<void> login(WidgetTester tester, [ComicSource? provider]) async {
    await open(tester, provider);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'a');
    await tester.enterText(find.byType(TextField).last, 'b');
    await tester.tap(find.text('继续'));
    await tester.pump();
  }

  testWidgets('success waits for the new account to be saved', (tester) async {
    final pending = source.pending = Completer<void>();
    await login(tester);
    expect(source.saves, 1);
    expect(find.text('登录成功'), findsNothing);
    expect(find.byType(TextField), findsNWidgets(2));
    pending.complete();
    await tester.pumpAndSettle();
    expect(source.saves, 1);
    expect(find.text('退出登录'), findsOneWidget);
    expect(find.text('登录成功'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a failed save leaves the login form ready for retry',
      (tester) async {
    source.blocked = true;
    await login(tester);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(source.isLogin, isFalse);
    expect(source.saves, 1);
    expect(source.written, isNull);
    expect(find.text('登录成功'), findsNothing);
    expect(find.text('登录失败'), findsOneWidget);
    expect(find.text('继续'), findsOneWidget);
    source.blocked = false;
    await tester.pump(const Duration(seconds: 3));
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(source.saves, 2);
    expect(source.written?['account'], ['a', 'b']);
    expect(find.text('退出登录'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('retry after a blocked profile write survives a reload',
      (tester) async {
    late ComicSource provider;
    provider = ComicSource.named(
        name: 'Example',
        key: 'storage',
        filePath: '',
        account: AccountConfig.named(
            login: (name, password) =>
                provider.saveLogin({'account': [name, password]}),
            logout: () {}));
    provider.data['option'] = 42;
    await provider.saveData();
    final blocked = Directory('${App.dataPath}/comic_source/storage.data.tmp')
      ..createSync();
    try {
      await login(tester, provider);
      await tester.pumpAndSettle();
      expect(find.text('登录成功'), findsNothing);
      expect(find.text('继续'), findsOneWidget);
      expect(provider.isLogin, isFalse);
      provider.data.clear();
      await tester.runAsync(provider.loadData);
      expect(provider.isLogin, isFalse);
      expect(provider.data['option'], 42);
    } finally {
      blocked.deleteSync();
    }
    await tester.pump(const Duration(seconds: 3));
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(find.text('退出登录'), findsOneWidget);
    provider.data.clear();
    await tester.runAsync(provider.loadData);
    expect(provider.isLogin, isTrue);
    expect(provider.data['option'], 42);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('cancelling the form does not write account data', (tester) async {
    await open(tester);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    App.globalBack();
    await tester.pumpAndSettle();
    expect(source.saves, 0);
  });

  testWidgets('logout reports a failed save and keeps the account',
      (tester) async {
    source.data['account'] = ['a', 'b'];
    source.blocked = true;
    await open(tester);
    await tester.tap(find.text('退出登录'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(source.isLogin, isTrue);
    expect(find.text('退出登录'), findsOneWidget);
    expect(find.textContaining('失败'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('failed logout persistence cannot revoke the previous session',
      (tester) async {
    var revoked = false;
    source = _Source(AccountConfig.named(
        allowReLogin: false, logout: () => revoked = true));
    source.data['account'] = 'ok';
    source.blocked = true;
    await open(tester);
    await tester.tap(find.text('退出登录'));
    await tester.pumpAndSettle();
    expect(revoked, isFalse);
    expect(source.isLogin, isTrue);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('logout waits for storage before revoking the session once',
      (tester) async {
    int revoked = 0;
    source = _Source(AccountConfig.named(
        allowReLogin: false, logout: () => revoked++));
    source.data['account'] = 'ok';
    final pending = source.pending = Completer<void>();
    await open(tester);
    await tester.tap(find.text('退出登录'));
    await tester.tap(find.text('退出登录'));
    await tester.pump();
    expect(revoked, 0);
    pending.complete();
    await tester.pumpAndSettle();
    expect(revoked, 1);
    expect(source.saves, 1);
    expect(source.isLogin, isFalse);
    expect(find.text('登录'), findsOneWidget);
  });

  for (final entry in {
    'jm': ['name', 'id'],
    'htmanga': ['name'],
    'ehentai': ['name'],
    'picacg': ['user', 'token'],
  }.entries) {
    testWidgets('logout clears only the stored profile for ${entry.key}',
        (tester) async {
      bool revoked = false;
      source = _Source(
          AccountConfig.named(allowReLogin: false, logout: () => revoked = true),
          key: entry.key);
      source.data.addAll({
        'account': ['a', 'b'],
        'option': 42,
        for (final key in entry.value) key: entry.key,
      });
      await open(tester);
      await tester.tap(find.text('退出登录'));
      await tester.pumpAndSettle();
      expect(revoked, isTrue);
      expect(source.written!['account'], isNull);
      expect(source.written!['option'], 42);
      for (final key in entry.value) {
        final value = source.written![key];
        expect(value == null || value == '', isTrue, reason: key);
      }
    });
  }

  testWidgets('malformed stored account is not submitted', (tester) async {
    source.data['account'] = ['a', 'b', 'extra'];
    await open(tester);
    await tester.tap(find.text('重新登录'));
    await tester.pump();
    expect(attempts, 0);
    expect(find.text('无数据'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a negative re-login result is not success', (tester) async {
    source.data['account'] = ['a', 'b'];
    accepted = false;
    await open(tester);
    await tester.tap(find.text('重新登录'));
    await tester.pump();
    expect(find.text('重新登录成功'), findsNothing);
    expect(find.text('登录失败'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  for (final throws in [false, true]) {
    testWidgets('a late re-login cannot undo a later logout (throws=$throws)',
        (tester) async {
      final pending = Completer<Res<bool>>();
      var started = false;
      var revoked = false;
      source = _Source(AccountConfig.named(
          login: (_, __) {
            started = true;
            return pending.future;
          },
          logout: () => revoked = true));
      source.data['account'] = ['a', 'b'];
      await open(tester);
      await tester.tap(find.text('重新登录'));
      await tester.pump();
      expect(started, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await open(tester);
      await tester.tap(find.text('退出登录'));
      await tester.pumpAndSettle();
      expect(revoked, isTrue);
      expect(source.isLogin, isFalse);
      expect(source.written!['account'], isNull);

      if (throws) {
        pending.completeError(StateError('offline'));
      } else {
        pending.complete(const Res.error('Login changed'));
      }
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(source.isLogin, isFalse);
      expect(source.saves, 1);
    });
  }

  testWidgets('closing accounts during a sign-in ignores the late callback',
      (tester) async {
    final pending = Completer<void>();
    source = _Source(AccountConfig.named(
        onLogin: (_) => pending.future, logout: () {}));
    await open(tester);
    await tester.tap(find.text('登录'));
    await tester.pumpWidget(const SizedBox.shrink());
    pending.complete();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
