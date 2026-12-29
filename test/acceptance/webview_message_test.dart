import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/pages/webview.dart';

void main() {
  test('desktop webview ignores empty, incomplete and invalid messages', () {
    final calls = <String>[];
    final view = DesktopWebview(
        initialUrl: 'about:blank',
        onTitleChange: (title, _) => calls.add(title));
    for (final message in ['', 'not json', '{"id":"document_created"}',
      '{"id":"document_created","data":{"title":null}}',
      '{"id":"document_created","data":{"title":"Bad","ua":123}}']) {
      expect(() => view.onMessage(message), returnsNormally);
    }
    expect(calls, isEmpty);
    view.onMessage(jsonEncode({
      'id': 'document_created',
      'data': {'title': 'NoUa'}
    }));
    expect(calls, ['NoUa']);
    expect(view.userAgent, isNull);
    view.onMessage(jsonEncode({
      'id': 'document_created',
      'data': {'title': 'Ready', 'ua': 'fake'}
    }));
    expect(calls, ['NoUa', 'Ready']);
    expect(view.userAgent, 'fake');
  });
}
