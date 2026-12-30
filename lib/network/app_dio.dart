import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/services.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:dio_http2_adapter/dio_http2_adapter.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/http_client.dart';
import 'package:pica_comic/network/jm_network/headers.dart' show getImgHeaders;
import '../base.dart';
import '../foundation/app.dart';

class MyLogInterceptor implements Interceptor {
  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    LogManager.addLog(LogLevel.error, "Network",
        "Request failed: ${err.type.name} ${err.response?.statusCode ?? ''}");
    switch(err.type) {
      case DioExceptionType.badResponse:
        var statusCode = err.response?.statusCode;
        if(statusCode != null){
          err = err.copyWith(message: "Invalid Status Code: $statusCode. "
              "${_getStatusCodeInfo(statusCode)}");
        }
      case DioExceptionType.connectionTimeout:
        err = err.copyWith(message: "Connection Timeout");
      case DioExceptionType.receiveTimeout:
        err = err.copyWith(message: "Receive Timeout: "
            "This indicates that the server is too busy to respond");
      case DioExceptionType.unknown:
        if(err.toString().contains("Connection terminated during handshake")) {
          err = err.copyWith(message: "Connection terminated during handshake: "
              "This may be caused by the firewall blocking the connection "
              "or your requests are too frequent.");
        } else if (err.toString().contains("Connection reset by peer")) {
          err = err.copyWith(message: "Connection reset by peer: "
              "The error is unrelated to app, please check your network.");
        }
      default: {}
    }
    handler.next(err);
  }

  static const errorMessages = <int, String>{
    400: "The Request is invalid.",
    401: "The Request is unauthorized.",
    403: "No permission to access the resource. Check your account or network.",
    404: "Not found.",
    429: "Too many requests. Please try again later.",
  };

  String _getStatusCodeInfo(int? statusCode){
    if(statusCode != null && statusCode >= 500) {
      return "This is server-side error, please try again later. "
          "Do not report this issue.";
    } else {
      return errorMessages[statusCode] ?? "";
    }
  }

  @override
  void onResponse(
      Response<dynamic> response, ResponseInterceptorHandler handler) {
    LogManager.addLog(
        (response.statusCode ?? 0) >= 400 ? LogLevel.error : LogLevel.info,
        "Network",
        "Response ${response.statusCode}");
    handler.next(response);
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    options.connectTimeout = const Duration(seconds: 15);
    options.receiveTimeout = const Duration(seconds: 15);
    options.sendTimeout = const Duration(seconds: 15);
    handler.next(options);
  }
}

class AppHttpAdapter implements HttpClientAdapter{
  HttpClientAdapter? adapter;

  final bool http2;

  AppHttpAdapter(this.http2);

  /// 收到过的回应的数量, 包含错误的状态码. 请求失败时不变则没有连上服务器
  static int responses = 0;

  // A later successful response is evidence of recovery. Don't poll a
  // disconnected device or treat the failed request itself as a signal.
  static final _recovered = StreamController<void>.broadcast();
  static Stream<void> get recovered => _recovered.stream;
  static bool _unavailable = false;

  /// A few source APIs perform a write with GET.
  static const noRetry = 'pica.noRetry';

  // A source action can outlive proxy setup, an interceptor or a redirect.
  // Keep this predicate local to the request, never in a header or global.
  static const canSend = 'pica.canSend';

  static Future<HttpClientAdapter> createAdapter(bool http2) async{
    return http2 ? Http2Adapter(ConnectionManager(
      idleTimeout: const Duration(seconds: 15),
      onClientCreate: (_, config) {
        if (proxyHttpOverrides?.proxyStr != null && appdata.settings[58] != "1") {
          config.proxy = Uri.parse('http://${proxyHttpOverrides?.proxyStr}');
        }
      },
    ),) : IOHttpClientAdapter();
  }

  // Pools are separated by destination IP and by the public-image exception.
  final _routes = <(String?, bool), IOHttpClientAdapter>{};

  static bool _cdn(String host) =>
      host.split('.').any((part) => RegExp(r'^cdn([0-9]+|-.+)?$').hasMatch(part));

  static bool _publicImage(RequestOptions options) {
    final uri = options.uri;
    if (options.method != 'GET' || options.data != null ||
        uri.scheme != 'https' || !_cdn(uri.host) ||
        uri.hasQuery || uri.userInfo.isNotEmpty ||
        options.responseType != ResponseType.stream &&
            !(options.responseType == ResponseType.bytes &&
              RegExp(r'\.(jpe?g|png|webp|gif|avif)$', caseSensitive: false)
                  .hasMatch(uri.path))) {
      return false;
    }
    // JM supplies fixed browser headers. Never allow an arbitrary Referer,
    // application header, or session just because the URL looks like an image.
    final defaults = getImgHeaders().map((k, v) => MapEntry(k.toLowerCase(), v));
    return options.headers.entries.every((entry) {
      final key = entry.key.toLowerCase();
      return const {
        'accept', 'accept-language', 'accept-encoding', 'user-agent',
        'connection', 'range'
      }.contains(key) ||
          (key == 'referer' || key == 'x-requested-with' ||
              key.startsWith('sec-fetch-')) &&
              defaults.containsKey(key) && defaults[key] == entry.value;
    });
  }

  HttpClientAdapter _transport(RequestOptions options, bool hasBody) {
    if (options.uri.scheme == 'http') {
      changeHost(options);
      return adapter!;
    }
    if (adapter is! IOHttpClientAdapter && adapter is! Http2Adapter) return adapter!;
    final address = _mappedAddress(options.uri);
    final image = adapter is IOHttpClientAdapter && !hasBody && _publicImage(options);
    if (address == null && !image) return adapter!;
    return _routes.putIfAbsent((address, image), () =>
        IOHttpClientAdapter(createHttpClient: () {
          final client = HttpClient();
          if (image) client.badCertificateCallback = (_, host, port) => _cdn(host);
          if (address != null) {
            client.connectionFactory = (uri, proxy, port) async {
              // The built-in CONNECT proxy applies the same IP rules itself.
              // HttpClient negotiates TLS inside that tunnel using the URL.
              if (proxy != null) return Socket.startConnect(proxy, port!);
              final tcp = await Socket.startConnect(address, uri.port);
              return ConnectionTask.fromSocket(
                  tcp.socket.then((socket) => SecureSocket.secure(socket,
                      host: uri.host, onBadCertificate: (_) => image)),
                  tcp.cancel);
            };
          }
          return client;
        }));
  }

  @override
  void close({bool force = false}) {
    for (final route in _routes.values) {
      route.close(force: force);
    }
    adapter?.close(force: force);
  }

  static String? _mappedAddress(Uri uri) {
    if (appdata.settings[58] == '0') return null;
    final config = jsonDecode(File("${App.dataPath}/rule.json").readAsStringSync());
    final address = config['rule']?[uri.host];
    return address is String && (config['sni'] ?? []).contains(uri.host)
        ? address : null;
  }

  /// Only plain HTTP may replace the host in the URL. TLS verifies its name.
  bool changeHost(RequestOptions options) {
    final uri = options.uri;
    if (uri.scheme != 'http') return false;
    final address = _mappedAddress(uri);
    if (address == null) return false;
    options.headers.putIfAbsent('host', () =>
        uri.hasPort ? '${uri.host}:${uri.port}' : uri.host);
    options.path = uri.replace(host: address).toString();
    options.queryParameters = {};
    return true;
  }

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async{
    adapter ??= await createAdapter(http2);
    for (var attempt = 0; ; attempt++) {
      try {
        final res = await fetchOnce(o, requestStream, cancelFuture);
        responses++;
        if (res.statusCode >= 500) {
          _unavailable = true;
        } else if (_unavailable && res.statusCode >= 200 && res.statusCode < 300) {
          _unavailable = false;
          _recovered.add(null);
        }
        return res;
      } catch (e) {
        // The server may have applied a write before the connection failed.
        final transient = e is SocketException ||
            e is DioException &&
                const {
                  DioExceptionType.connectionTimeout,
                  DioExceptionType.receiveTimeout,
                  DioExceptionType.connectionError,
                }.contains(e.type);
        if (transient || e is HttpException ||
            (e is DioException && e.error is HttpException)) {
          _unavailable = true;
        }
        if (!transient || attempt > 0 || o.extra[noRetry] == true ||
            requestStream != null ||
            (o.method != 'GET' && o.method != 'HEAD')) {
          rethrow;
        }
        LogManager.addLog(LogLevel.error, "Network",
            "Request failed (${e.runtimeType}), retrying");
        await Future.delayed(const Duration(seconds: 1));
        final cancelled = o.cancelToken?.cancelError;
        if (cancelled != null) throw cancelled;
      }
    }
  }

  Future<ResponseBody> fetchOnce(RequestOptions o, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async{
    var options = o.copyWith();
    // Paths, bodies and headers can all contain account data.
    LogManager.addLog(LogLevel.info, "Network", "Sending request");
    // Native redirect following forwards arbitrary application headers.
    // Keep one policy regardless of whether address mapping is enabled.
    options.followRedirects = false;
    final redirects = <RedirectRecord>[];
    var current = o.uri;
    var jar = RedirectSession.forRequest(o);
    while (true) {
      final allowed = o.extra[canSend];
      if (allowed is bool Function() && !allowed()) {
        throw DioException.requestCancelled(
            requestOptions: o, reason: 'Source session changed');
      }
      final transport = _transport(options, requestStream != null);
      final res = await transport.fetch(options, requestStream, cancelFuture);
      final location = res.headers['location']?.firstOrNull;
      if (!o.followRedirects ||
          requestStream != null ||
          (o.method != 'GET' && o.method != 'HEAD') ||
          !const {301, 302, 303, 307, 308}.contains(res.statusCode) ||
          location == null) {
        if (redirects.isNotEmpty) res.redirects = redirects;
        return checkCookie(res);
      }
      await res.stream.listen(null).cancel();
      final target = current.resolve(location);
      if (redirects.length >= o.maxRedirects ||
          !const {'http', 'https'}.contains(target.scheme) ||
          target.host.isEmpty ||
          target.userInfo.isNotEmpty) {
        throw DioException(requestOptions: o, message: 'Invalid redirect');
      }
      options.headers.removeWhere((name, _) =>
          !const {'accept', 'accept-language', 'user-agent'}
              .contains(name.toLowerCase()));
      // Re-evaluate path, expiry and Secure on every hop. Once a redirect
      // leaves the origin, the rest of that chain stays anonymous.
      if (current.origin != target.origin) jar = null;
      if (jar != null) {
        final session = await jar.forRedirect(
            current, target, checkCookie(res).headers['set-cookie'] ?? const []);
        if (session.isNotEmpty) options.headers['cookie'] = session;
      }
      redirects.add(RedirectRecord(res.statusCode, o.method, target));
      current = target;
      options.path = target.toString();
      options.queryParameters = {};
    }
  }

  /// 检查cookie是否合法, 去除无效cookie
  ResponseBody checkCookie(ResponseBody res){
    if(res.headers["set-cookie"] == null){
      return res;
    }

    var cookies = <String>[];

    var invalid = <String>[];

    for(var cookie in res.headers["set-cookie"]!){
      try{
        Cookie.fromSetCookieValue(cookie);
        cookies.add(cookie);
      }
      catch(e){
       invalid.add(cookie);
      }
    }

    if(cookies.isNotEmpty){
      res.headers["set-cookie"] = cookies;
    }
    else{
      res.headers.remove("set-cookie");
    }

    if(invalid.isNotEmpty){
      res.headers["invalid-cookie"] = invalid;
    }

    return res;
  }
}

Dio logDio([BaseOptions? options, bool http2 = false]) {
  var dio = Dio(options)..interceptors.add(MyLogInterceptor());
  dio.httpClientAdapter = AppHttpAdapter(http2);
  return dio;
}


