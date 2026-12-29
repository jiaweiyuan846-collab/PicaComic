import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/components.dart';

void main() {
  Future<void> show(WidgetTester tester, TabController controller) =>
      tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: FilledTabBar(
                  controller: controller,
                  tabs: List.generate(controller.length, (i) => Tab(text: '$i'))))));

  for (final count in [0, 1]) {
    testWidgets('the tab list can grow from $count', (tester) async {
      final first = TabController(length: count, vsync: tester);
      final second = TabController(length: 2, vsync: tester);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      await show(tester, first);
      await show(tester, second);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('1'), findsOneWidget);
    });
  }

  testWidgets('the disposed tab bar stops listening', (tester) async {
    final controller = TabController(length: 2, vsync: tester);
    addTearDown(controller.dispose);
    await show(tester, controller);
    await tester.pumpWidget(const SizedBox());
    controller.index = 1;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
