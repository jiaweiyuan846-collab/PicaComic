import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

/// No sockets. The test completes the pending GET with a chosen status code.
class DelayedClient extends Fake implements HttpClient {
  final _result = Completer<HttpClientResponse>();
  bool started = false;

  void respond(int status) => _result.complete(_Response(status));

  @override
  set idleTimeout(Duration timeout) {}

  @override
  set connectionTimeout(Duration? timeout) {}

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    started = true;
    return _Request(_result.future);
  }

  @override
  void close({bool force = false}) {}
}

class _Headers extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  void forEach(void Function(String, List<String>) action) {}
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.result);
  final Future<HttpClientResponse> result;

  @override
  final headers = _Headers();

  @override
  set followRedirects(bool value) {}

  @override
  set maxRedirects(int value) {}

  @override
  set persistentConnection(bool value) {}

  @override
  Future<HttpClientResponse> close() => result;
}

class _Response extends Fake implements HttpClientResponse {
  _Response(this.statusCode);

  @override
  final int statusCode;

  @override
  final headers = _Headers();

  @override
  String get reasonPhrase => 'test';

  @override
  bool get isRedirect => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  Stream<R> cast<R>() => Stream.value(Uint8List.fromList([1])).cast<R>();
}
