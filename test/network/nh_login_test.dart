import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/nhentai_network/login.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';

import '../fake_webdav.dart';

void main() {
  const channel = MethodChannel('webview_window');
  const messages = MethodChannel('webview_message/client_channel');
  final messenger = TestWidgetsFlutterBinding.ensureInitialized()
      .defaultBinaryMessenger;
  final client = NhentaiNetwork();
  var completions = 0;
  var launched = false;
  var fields = <String>[];

  setUpAll(() async {
    final root = await initTestApp();
    addTearDown(() => root.deleteSync(recursive: true));
  });
  setUp(() {
    completions = 0;
    launched = false;
    fields = [];
    client.baseUrl = 'https://example.invalid';
    client.logged = false;
    client.cookieJar = SingleInstanceCookieJar(':memory:');
    messenger.setMockMethodCallHandler(messages, (_) async => null);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'isWebviewAvailable':
          return true;
        case 'create':
          return 1;
        case 'launch':
          launched = true;
        case 'getAllCookies':
          return [
            for (final name in fields)
              {'name': name, 'value': 'sample', 'domain': 'example.invalid', 'path': '/'}
          ];
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(messages, null);
    client.cookieJar!.dispose();
    SingleInstanceCookieJar.instance = null;
  });

  Future<void> event(WidgetTester tester, String name) async {
    final data = const StandardMethodCodec().encodeMethodCall(MethodCall(name, {
      'id': 1,
      if (name == 'onWebMessageReceived')
        'message': jsonEncode({
          'id': 'document_created',
          'data': {'title': 'nhentai test'}
        }),
    }));
    await messenger.handlePlatformMessage(channel.name, data, null);
    await tester.pump();
  }

  Future<void> open(WidgetTester tester) async {
    nhLogin(() => completions++);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(launched, isTrue);
  }

  testWidgets('closing the sign-in window completes a cancelled login once',
      (tester) async {
    await open(tester);
    await event(tester, 'onWindowClose');
    expect(client.logged, isFalse);
    expect(completions, 1);
  });

  testWidgets('a page without a session does not complete sign-in',
      (tester) async {
    fields = ['XSRF-TOKEN'];
    await open(tester);
    await event(tester, 'onWebMessageReceived');
    final completedEarly = completions;
    await event(tester, 'onWindowClose');
    expect(client.logged, isFalse);
    expect(completedEarly, 0);
    expect(completions, 1);
  });

  testWidgets('a confirmed login survives the subsequent close event',
      (tester) async {
    fields = ['sessionid'];
    await open(tester);
    await event(tester, 'onWebMessageReceived');
    await event(tester, 'onWindowClose');
    expect(client.logged, isTrue);
    expect(completions, 1);
    expect(client.cookieJar!.loadForRequest(Uri.parse(client.baseUrl)), hasLength(1));
  });
}
