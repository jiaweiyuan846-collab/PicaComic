import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio_cookie_manager/dio_cookie_manager.dart';
import 'package:pica_comic/foundation/session_gate.dart';
import 'package:sqlite3/sqlite3.dart';

class CookieJarSql {
  late Database _db;

  final String path;

  CookieJarSql(this.path){
    init();
  }

  void init() {
    _db = sqlite3.open(path);
    _db.execute('''
      CREATE TABLE IF NOT EXISTS cookies (
        name TEXT NOT NULL,
        value TEXT NOT NULL,
        domain TEXT NOT NULL,
        path TEXT,
        expires INTEGER,
        secure INTEGER,
        httpOnly INTEGER,
        PRIMARY KEY (name, domain, path)
      );
    ''');
  }

  /// Throws if [file] is not a database that this class can read.
  static void check(File file) {
    final db = sqlite3.open(file.path);
    try {
      if (db.select("PRAGMA quick_check(1);").first.columnAt(0) != "ok") {
        throw const FormatException("Damaged cookie database");
      }
      final rows = db.select("SELECT name, value, domain, path, expires, "
          "secure, httpOnly FROM cookies;");
      for (final row in rows) {
        if (row["name"] is! String ||
            row["value"] is! String ||
            row["domain"] is! String ||
            row["path"] is! String ||
            row["expires"] is! int?) {
          throw const FormatException("Damaged cookie");
        }
      }
    } finally {
      db.dispose();
    }
  }

  void saveFromResponse(Uri uri, List<Cookie> cookies) {
    if (cookies.isEmpty) return;
    _db.execute('SAVEPOINT save_session');
    try {
      _store(uri, cookies);
      _db.execute('RELEASE save_session');
    } catch (_) {
      _db.execute('ROLLBACK TO save_session');
      _db.execute('RELEASE save_session');
      rethrow;
    }
  }

  void _store(Uri uri, List<Cookie> cookies) {
    final now = DateTime.now();
    for (final cookie in cookies) {
      final domain = (cookie.domain ?? uri.host).toLowerCase();
      final host = domain.startsWith('.') ? domain.substring(1) : domain;
      if (host.isEmpty ||
          host != uri.host &&
              (!host.contains('.') ||
                  InternetAddress.tryParse(uri.host) != null ||
                  !uri.host.endsWith('.$host'))) {
        continue;
      }
      final path = cookie.path?.startsWith('/') == true ? cookie.path! : '/';
      final maxAge = cookie.maxAge;
      // Clamp before constructing a Duration so a huge age cannot wrap.
      final maxSeconds = (8640000000000000 - now.millisecondsSinceEpoch) ~/ 1000;
      final expires = maxAge == null
          ? cookie.expires
          : now.add(Duration(seconds: maxAge.clamp(0, maxSeconds)));
      // Old records use a bare domain. Replace both spellings atomically,
      // retaining the new host-only or subdomain scope and the exact path.
      _db.execute('''
        DELETE FROM cookies
        WHERE name = ? AND path = ? AND domain COLLATE NOCASE IN (?, ?);
      ''', [cookie.name, path, host, '.$host']);
      if (expires != null && !expires.isAfter(now)) continue;
      _db.execute('''
        INSERT INTO cookies (name, value, domain, path, expires, secure, httpOnly)
        VALUES (?, ?, ?, ?, ?, ?, ?);
      ''', [
        cookie.name,
        cookie.value,
        domain,
        path,
        expires?.millisecondsSinceEpoch,
        cookie.secure ? 1 : 0,
        cookie.httpOnly ? 1 : 0
      ]);
    }
  }

  List<Cookie> _loadWithDomain(String domain) {
    var rows = _db.select('''
      SELECT name, value, domain, path, expires, secure, httpOnly
      FROM cookies
      WHERE domain = ?;
    ''', [domain]);

    return rows
        .map((row) => Cookie(
              row["name"] as String,
              row["value"] as String,
            )
              ..domain = row["domain"] as String
              ..path = row["path"] as String
              ..expires = row["expires"] == null
                  ? null
                  : DateTime.fromMillisecondsSinceEpoch(row["expires"] as int)
              ..secure = row["secure"] == 1
              ..httpOnly = row["httpOnly"] == 1)
        .toList();
  }

  List<String> _getAcceptedDomains(String host) {
    var acceptedDomains = <String>[host];
    if (InternetAddress.tryParse(host) != null) return acceptedDomains;
    var hostParts = host.split(".");
    for (var i = 0; i < hostParts.length - 1; i++) {
      acceptedDomains.add(".${hostParts.sublist(i).join(".")}");
    }
    return acceptedDomains;
  }

  List<Cookie> loadForRequest(Uri uri) {
    // if uri.host is example.example.com, acceptedDomains will be [".example.example.com", ".example.com", "example.com"]
    var acceptedDomains = _getAcceptedDomains(uri.host);

    var cookies = <Cookie>[];
    for (var domain in acceptedDomains) {
      cookies.addAll(_loadWithDomain(domain));
    }

    // check expires
    var expires = cookies.where((cookie) =>
        cookie.expires != null && cookie.expires!.isBefore(DateTime.now()));
    for (var cookie in expires) {
      _db.execute('''
        DELETE FROM cookies
        WHERE name = ? AND domain = ? AND path = ?;
      ''', [cookie.name, cookie.domain, cookie.path]);
    }

    return cookies
        .where((element) =>
            !expires.contains(element) &&
            (!element.secure || uri.scheme == 'https' || uri.scheme == 'wss') &&
            _checkPathMatch(uri, element.path))
        .toList();
  }

  bool _checkPathMatch(Uri uri, String? cookiePath) {
    if (cookiePath == null || cookiePath == '/') return true;
    if (!uri.path.startsWith(cookiePath)) return false;
    return uri.path == cookiePath ||
        cookiePath.endsWith('/') ||
        uri.path[cookiePath.length] == '/';
  }

  void saveFromResponseCookieHeader(Uri uri, List<String> cookieHeader) {
    final cookies = cookieHeader.map((header) {
      final cookie = Cookie.fromSetCookieValue(header);
      final domain = cookie.domain;
      if (domain != null && !domain.startsWith('.') && domain.contains('.') &&
          InternetAddress.tryParse(domain) == null) {
        cookie.domain = '.$domain';
      }
      if (cookie.path?.startsWith('/') != true) {
        final end = uri.path.lastIndexOf('/');
        cookie.path = end <= 0 ? '/' : uri.path.substring(0, end);
      }
      return cookie;
    }).toList();
    saveFromResponse(uri, cookies);
  }

  String loadForRequestCookieHeader(Uri uri) {
    var cookies = loadForRequest(uri);
    final map = <String, Cookie>{};
    for (final cookie in cookies) {
      final current = map[cookie.name];
      if (current == null || cookie.path!.length > current.path!.length) {
        // loadForRequest lists the exact host before its parent domains.
        map[cookie.name] = cookie;
      }
    }
    return map.entries.map((cookie) => "${cookie.value.name}=${cookie.value.value}").join("; ");
  }

  void delete(Uri uri, String name) {
    var acceptedDomains = _getAcceptedDomains(uri.host);
    for (var domain in acceptedDomains) {
      _db.execute('''
        DELETE FROM cookies
        WHERE name = ? AND domain = ? AND path = ?;
      ''', [name, domain, uri.path.isEmpty ? '/' : uri.path]);
    }
  }

  void deleteUri(Uri uri) {
    var acceptedDomains = _getAcceptedDomains(uri.host);
    for (var domain in acceptedDomains) {
      _db.execute('''
        DELETE FROM cookies
        WHERE domain = ?;
      ''', [domain]);
    }
  }

  void deleteAll() {
    _db.execute('''
      DELETE FROM cookies;
    ''');
  }

  void dispose() {
    _db.dispose();
  }
}

class SingleInstanceCookieJar extends CookieJarSql {
  factory SingleInstanceCookieJar(String path) =>
      instance ??= SingleInstanceCookieJar._create(path);

  SingleInstanceCookieJar._create(super.path);

  static SingleInstanceCookieJar? instance;
}

// The adapter follows redirects below Dio's interceptors. Bind each request
// to the same session that handled its initial path, including pending logins.
abstract interface class RedirectSession {
  static final _requests = Expando<RedirectSession>();
  static RedirectSession? forRequest(RequestOptions request) => _requests[request];

  FutureOr<String> forRedirect(Uri from, Uri to, List<String> headers);
}

class AppCookieManager extends CookieManager implements RedirectSession {
  const AppCookieManager(super.cookieJar);

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    RedirectSession._requests[options] = this;
    super.onRequest(options, handler);
  }

  @override
  Future<String> forRedirect(Uri from, Uri to, List<String> headers) async {
    await cookieJar.saveFromResponse(
        from, headers.map(Cookie.fromSetCookieValue).toList());
    final cookies = await cookieJar.loadForRequest(to);
    return CookieManager.getCookies(cookies
        .where((cookie) => !cookie.secure || to.scheme == 'https')
        .toList());
  }
}

class _SqlRedirectSession implements RedirectSession {
  _SqlRedirectSession(this.cookieJar, this.epoch, this.canSave);

  final CookieJarSql cookieJar;
  final int epoch;
  final bool Function()? canSave;

  @override
  String forRedirect(Uri from, Uri to, List<String> headers) {
    if (!SessionGate.canWrite(epoch) || (canSave != null && !canSave!())) {
      return '';
    }
    cookieJar.saveFromResponseCookieHeader(from, headers);
    return cookieJar.loadForRequestCookieHeader(to);
  }
}

class CookieManagerSql extends Interceptor implements RedirectSession {
  final CookieJarSql cookieJar;
  final bool Function(RequestOptions options)? canSave;

  CookieManagerSql(this.cookieJar, {this.canSave});

  static final _requestEpoch = Expando<int>();

  static CookieJarSql? forRequest(RequestOptions request) {
    final session = RedirectSession.forRequest(request);
    return session is _SqlRedirectSession
        ? session.cookieJar
        : session is CookieManagerSql
            ? session.cookieJar
            : null;
  }

  @override
  String forRedirect(Uri from, Uri to, List<String> headers) {
    cookieJar.saveFromResponseCookieHeader(from, headers);
    return cookieJar.loadForRequestCookieHeader(to);
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final epoch = SessionGate.epoch;
    _requestEpoch[options] = epoch;
    RedirectSession._requests[options] = _SqlRedirectSession(
      cookieJar,
      epoch,
      canSave == null ? null : () => canSave!(options),
    );
    if (canSave == null || canSave!(options)) {
      var cookies = cookieJar.loadForRequestCookieHeader(options.uri);
      if (cookies.isNotEmpty) {
        options.headers["cookie"] = cookies;
      }
    }
    handler.next(options);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    if (SessionGate.canWrite(_requestEpoch[response.requestOptions]) &&
        (canSave == null || canSave!(response.requestOptions))) {
      cookieJar.saveFromResponseCookieHeader(
          response.realUri, response.headers["set-cookie"] ?? []);
    }
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    handler.next(err);
  }
}
