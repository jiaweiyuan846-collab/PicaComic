import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

/// No sockets. The test supplies the status and optional response body.
class DelayedClient extends Fake implements HttpClient {
  final _result = Completer<HttpClientResponse>();
  bool started = false;

  void respond(int status, {String? body}) =>
      _result.complete(_Response(status, body));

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
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  Future<HttpClientResponse> close() => result;
}

class _Response extends Fake implements HttpClientResponse {
  _Response(this.statusCode, this.body);

  final String? body;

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
  Stream<R> cast<R>() => Stream.value(
      body == null ? Uint8List.fromList([1]) : utf8.encode(body!)).cast<R>();
}
