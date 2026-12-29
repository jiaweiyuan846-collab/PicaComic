import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/pages/webview.dart';

class _Controller extends Fake implements InAppWebViewController {
  WebUri? url;

  @override
  Future<WebUri?> getUrl() async => url;
}

void main() {
  test('webview actions keep the full address or wait for navigation', () async {
    final controller = _Controller();
    expect(await controller.currentLink(), isNull);
    const address = 'https://example.invalid/reader?id=7#p2';
    controller.url = WebUri(address);
    expect(await controller.currentLink(), address);
  });
}
