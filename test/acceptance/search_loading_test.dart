import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/network/res.dart';

import 'sync_harness.dart';

class _Search extends StatefulWidget {
  const _Search(this.request);

  final Future<Res<int>> Function() request;

  @override
  State<_Search> createState() => _SearchState();
}

class _SearchState extends LoadingState<_Search, int> {
  @override
  Future<Res<int>> loadData() => widget.request();

  @override
  Widget buildContent(BuildContext context, int data) => Text('$data');
}

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  for (final retry in [false, true]) {
    testWidgets('ignore a late search response after leaving (retry=$retry)',
        (tester) async {
      final pending = Completer<Res<int>>();
      var attempts = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: _Search(() {
            attempts++;
            if (retry && attempts == 1) {
              return Future.value(const Res.error('offline'));
            }
            return pending.future;
          }),
        ),
      ));
      await tester.pump();
      if (retry) {
        await tester.tap(find.text('Retry'));
        await tester.pump();
      }
      expect(attempts, retry ? 2 : 1);
      await tester.pumpWidget(const SizedBox());
      pending.complete(retry ? const Res.error('offline') : const Res(1));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a search exception leaves a working retry button', (tester) async {
    var attempts = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: _Search(() async {
          if (++attempts == 1) throw StateError('offline');
          return const Res(42);
        }),
      ),
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('42'), findsOneWidget);
  });
}
