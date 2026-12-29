import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/components.dart';

void main() {
  testWidgets('the selected option may disappear on a rebuild', (tester) async {
    Future<void> show(List<String> values) => tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Select(initialValue: 1, values: values, onChange: (_) {}))));
    await show(['A', 'B']);
    expect(find.text('B'), findsOneWidget);
    await show(['A']);
    expect(tester.takeException(), isNull);
    expect(find.text('B'), findsNothing);
  });
}
