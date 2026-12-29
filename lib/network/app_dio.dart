import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/services.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:dio_http2_adapter/dio_http2_adapter.dart';
import 'package:pica_comic/network/http_client.dart';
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

  /// A few source APIs perform a write with GET.
  static const noRetry = 'pica.noRetry';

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

  // Never reuse a connection accepted for public images for a private request.
  IOHttpClientAdapter? _images;

  static bool _cdn(String host) =>
      host.split('.').any((part) => RegExp(r'^cdn([0-9]+|-.+)?$').hasMatch(part));

  HttpClientAdapter _transport(RequestOptions options) {
    final uri = options.uri;
    if (adapter is IOHttpClientAdapter &&
        options.method == 'GET' &&
        options.responseType == ResponseType.stream &&
        options.data == null &&
        uri.scheme == 'https' && _cdn(uri.host) &&
        !uri.hasQuery && uri.userInfo.isEmpty &&
        options.headers.keys.every((key) => const {
          'accept', 'accept-language', 'accept-encoding', 'user-agent',
          'connection', 'range'
        }.contains(key.toLowerCase()))) {
      return _images ??= IOHttpClientAdapter(createHttpClient: () {
        return HttpClient()
          ..badCertificateCallback = (_, host, port) => _cdn(host);
      });
    }
    return adapter!;
  }

  @override
  void close({bool force = false}) {
    _images?.close(force: force);
    adapter?.close(force: force);
  }


  /// 直接使用ip访问绕过sni
  bool changeHost(RequestOptions options){
    var config = const JsonDecoder().convert(File("${App.dataPath}/rule.json").readAsStringSync());
    final uri = options.uri;
    final address = config["rule"]?[uri.host];
    if ((config["sni"] ?? []).contains(uri.host) && address is String) {
      options.headers.putIfAbsent('host', () => uri.hasPort ? '${uri.host}:${uri.port}' : uri.host);
      options.path = uri.replace(host: address).toString();
      options.queryParameters = {};
      return true;
    }
    return false;
  }

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async{
    adapter ??= await createAdapter(http2);
    for (var attempt = 0; ; attempt++) {
      try {
        final res = await fetchOnce(o, requestStream, cancelFuture);
        responses++;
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
    final mapping = appdata.settings[58] != "0";
    if (mapping) changeHost(options);
    options.followRedirects = false;
    final redirects = <RedirectRecord>[];
    var current = o.uri;
    while (true) {
      final transport = requestStream == null ? _transport(options) : adapter!;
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
      redirects.add(RedirectRecord(res.statusCode, o.method, target));
      current = target;
      options.path = target.toString();
      options.queryParameters = {};
      if (mapping) changeHost(options);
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


