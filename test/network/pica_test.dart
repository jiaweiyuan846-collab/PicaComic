import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/cache_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';

import '../fake_webdav.dart';

// Only the path and the synthetic response matter. No sockets or headers.
class _Client extends Fake implements HttpClient {
  _Client(this.reply);

  final FutureOr<_Response> Function(Uri) reply;

  @override
  Duration? connectionTimeout;

  @override
  set idleTimeout(Duration value) {}

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _Request(await reply(url));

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
  _Request(this.response);

  final _Response response;

  @override
  final headers = _Headers();

  @override
  set followRedirects(bool value) {}

  @override
  set persistentConnection(bool value) {}

  @override
  set maxRedirects(int value) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  Future<HttpClientResponse> close() async => response;
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(this.statusCode, this.payload);

  final Map<String, dynamic> payload;

  @override
  final int statusCode;

  @override
  final headers = _Headers();

  @override
  final redirects = const <RedirectInfo>[];

  @override
  bool get isRedirect => false;

  @override
  String get reasonPhrase => 'test';

  @override
  StreamSubscription<List<int>> listen(void Function(List<int>)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    final data = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    return Stream<List<int>>.value(data).listen(onData,
        onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Malformed extends _Response {
  _Malformed() : super(200, {});

  @override
  StreamSubscription<List<int>> listen(void Function(List<int>)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    final data = Uint8List.fromList(utf8.encode('private-marker{'));
    return Stream<List<int>>.value(data).listen(onData,
        onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }
}

Future<T> _withResponses<T>(
    FutureOr<_Response> Function(Uri) reply, Future<T> Function() body) {
  return runZoned(
      () => HttpOverrides.runZoned(body, createHttpClient: (_) => _Client(reply)),
      zoneSpecification: ZoneSpecification(print: (_, __, ___, ____) {}));
}

_Response _signedIn() => _Response(200, {
      'message': 'success',
      'data': {'token': 'updated'}
    });

_Response _profile() => _Response(200, {
      'data': {
        'user': {
          '_id': 'a',
          'name': 'sample',
          'email': '',
          'exp': 1,
          'level': 1,
          'title': ''
        }
      }
    });

void main() {
  setUpAll(() async {
    final root = await initTestApp();
    addTearDown(() => root.deleteSync(recursive: true));
    appdata.settings[8] = '';
    appdata.settings[58] = '0';
    ComicSource.sources = [picacg];
  });
  setUp(() {
    picacg.data = {'token': 'sample'};
    PicacgNetwork.cache = null;
  });

  for (final type in ['eps', 'pages']) {
    for (final pages in [0, null, '1']) {
      test('$type pagination with count $pages stops after one request',
          () async {
        var calls = 0;
        final result = await _withResponses((uri) {
          if (++calls > 1) return _Response(400, {'message': 'extra request'});
          return _Response(200, {
            'data': {
              type: {
                'pages': pages,
                'docs': [
                  {
                    'title': 'one',
                    'media': {'fileServer': 'example', 'path': 'one'}
                  }
                ]
              }
            }
          });
        }, () => type == 'eps'
            ? network.getEps('1')
            : network.getComicContent('1', 1));
        expect(calls, 1);
        if (pages == '1') {
          expect(result.data, hasLength(1));
        } else {
          expect(result.error, true);
        }
      });
    }
  }

  test('malformed image metadata returns an error instead of throwing', () async {
    final result = await _withResponses((uri) {
      return _Response(200, {
        'data': {
          'pages': {
            'pages': 1,
            'docs': [{}]
          }
        }
      });
    }, () => network.getComicContent('1', 1));
    expect(result.error, isTrue);
  });

  for (final lateReply in [false, true]) {
    test('search and favorites share one sign-in (late 401=$lateReply)', () async {
      picacg.data['account'] = ['sample', 'input'];
      var logins = 0;
      final first = <String>{};
      final both = Completer<void>();
      final renewed = Completer<void>();
      final results = await _withResponses((uri) async {
        if (uri.path.endsWith('/sign-in')) {
          logins++;
          return _signedIn();
        }
        if (uri.path.endsWith('/profile')) return _profile();
        if (first.add(uri.path)) {
          if (first.length == 2) both.complete();
          await both.future;
          if (lateReply && uri.path.endsWith('/favourite')) await renewed.future;
          return _Response(401, {});
        }
        return _Response(200, {
          'data': {
            'comics': {'docs': [], 'pages': 1}
          }
        });
      }, () => Future.wait([
        network.search('sample', 'dd', 1).whenComplete(renewed.complete),
        network.getFavorites(1, false),
      ]));
      expect(results.map((r) => r.success), [true, true]);
      expect(logins, 1);
    });
  }

  test('refreshing an expired profile accepts its own new sign-in', () async {
    picacg.data['account'] = ['sample', 'input'];
    var profiles = 0;
    final result = await _withResponses((uri) {
      if (uri.path.endsWith('/sign-in')) return _signedIn();
      return ++profiles == 1 ? _Response(401, {}) : _profile();
    }, network.updateProfile);
    expect(result.success, isTrue);
    expect(network.user?.name, 'sample');
    await picacg.loadData();
    expect(network.user?.name, 'sample');
  });

  test('do not replay a delayed 401 under a replacement account', () async {
    picacg.data['account'] = ['sample', 'input'];
    var calls = 0;
    final result = await _withResponses((uri) {
      calls++;
      picacg.data = {...picacg.data, 'account': ['other', 'input']};
      return _Response(401, {});
    }, () => network.getFavorites(1, false));
    expect(result.error, isTrue);
    expect(calls, 1);
  });

  test('concurrent rejected renewals are shared and a later retry can proceed',
      () async {
    picacg.data['account'] = ['sample', 'input'];
    var logins = 0;
    await _withResponses((uri) {
      if (uri.path.endsWith('/sign-in')) {
        return ++logins == 1 ? _Response(401, {}) : _signedIn();
      }
      return _profile();
    }, () async {
      final results = await Future.wait([picacg.reLogin(), picacg.reLogin()]);
      expect(results, [false, false]);
      expect(logins, 1);
      expect(await picacg.reLogin(), isTrue);
      expect(logins, 2);
    });
  });

  test('a rejected sign-in never retries with the stored account', () async {
    picacg.data['account'] = ['sample', 'previous'];
    var calls = 0;
    final result = await _withResponses((uri) {
      if (++calls > 2) return _Response(400, {'message': 'extra request'});
      return _Response(401, {});
    }, () => network.login('sample', 'input'));
    expect(result.error, isTrue);
    expect(calls, 1);
  });

  test('a missing sign-in result cannot replace the active account', () async {
    final result = await _withResponses((uri) => _Response(200, {
          'message': 'success',
          'data': <String, dynamic>{}
        }), () => network.login('sample', 'input'));
    expect(result.error, isTrue);
  });

  test('a malformed profile produces a recoverable error', () async {
    final result = await _withResponses(
        (uri) => _Response(200, {}), () => network.getProfile());
    expect(result.error, isTrue);
  });

  test('repeated authorization failures stop after one refresh', () async {
    picacg.data['account'] = ['sample', 'previous'];
    var calls = 0;
    final result = await _withResponses((uri) {
      if (++calls > 5) return _Response(400, {'message': 'extra request'});
      if (uri.path.endsWith('/sign-in')) {
        return _Response(200, {
          'message': 'success',
          'data': {'token': 'candidate'}
        });
      }
      if (uri.path.endsWith('/profile')) {
        return _Response(200, {
          'data': {
            'user': {
              '_id': 'a',
              'name': 'sample',
              'email': '',
              'exp': 1,
              'level': 1,
              'title': ''
            }
          }
        });
      }
      return _Response(401, {});
    }, () => network.getCategories());
    expect(result.error, isTrue);
    expect(calls, 4);
  });

  for (final type in ['eps', 'pages']) {
    test('$type must match the requested page number on each response', () async {
      for (final duplicate in [true, false]) {
        var calls = 0;
        final result = await _withResponses((uri) {
          calls++;
          return _Response(200, {
            'data': {
              type: {
                'page': duplicate ? 1 : '$calls',
                'pages': 2,
                'docs': [
                  {
                    'title': '$calls',
                    'media': {'fileServer': 'example', 'path': '$calls'}
                  }
                ]
              }
            }
          });
        }, () => type == 'eps'
            ? network.getEps('1')
            : network.getComicContent('1', 1));
        expect(result.error, duplicate);
        expect(calls, 2);
        if (!duplicate) expect(result.data, hasLength(2));
      }
    });
  }

  for (final method in ['get', 'post']) {
    test('malformed $method body is absent from logs and user errors', () async {
      LogManager.clear();
      final result = await _withResponses((_) => _Malformed(), () =>
          method == 'get'
              ? network.get('https://example.invalid/api', expiredTime: CacheExpiredTime.no)
              : network.post('https://example.invalid/api', null));
      expect(result.error, isTrue);
      expect(LogManager.logs.any((e) => e.content.contains('private-marker')),
          isFalse);
      expect(result.errorMessage!.contains('private-marker'), isFalse);
    });
  }
}
