import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/window_frame.dart';

void main() {
  testWidgets('a delayed maximized state is ignored after hiding the frame',
      (tester) async {
    const channel = MethodChannel('window_manager');
    final messenger = tester.binding.defaultBinaryMessenger;
    final reply = Completer<bool>();
    var requested = false;
    messenger.setMockMethodCallHandler(channel, (call) {
      expect(call.method, 'isMaximized');
      requested = true;
      return reply.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: WindowButtons()),
    ));
    expect(requested, isTrue);
    await tester.pumpWidget(const SizedBox());
    reply.complete(true);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
