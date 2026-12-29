import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/accounts_page.dart';

import 'sync_harness.dart';

class _Source extends ComicSource {
  _Source(AccountConfig config)
      : super.named(name: 'Example', key: 'fake', filePath: '', account: config);

  int saves = 0;
  bool blocked = false;
  Completer<void>? pending;

  @override
  Future<void> saveData() async {
    saves++;
    await pending?.future;
    if (blocked) throw StateError('disk');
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
          source.data['account'] = ['a', 'b'];
          return const Res(true);
        },
        logout: () {}));
  });
  tearDown(() => ComicSource.sources = []);

  Future<void> open(WidgetTester tester) async {
    ComicSource.sources = [source];
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const AccountsPage()));
  }

  Future<void> login(WidgetTester tester) async {
    await open(tester);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'a');
    await tester.enterText(find.byType(TextField).last, 'b');
    await tester.tap(find.text('继续'));
    await tester.pump();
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
