import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

final png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

/// The smallest complete zip.
final emptyZip = <int>[80, 75, 5, 6, ...List.filled(18, 0)];

/// Why tests with real backups can not run, or null if they can. The library
/// is built together with the app, so it must be added to the PATH for tests.
final String? zipMissing = () {
  final name = Platform.isWindows
      ? 'zip_flutter.dll'
      : Platform.isMacOS
          ? 'zip_flutter.framework/zip_flutter'
          : 'libzip_flutter.so';
  try {
    DynamicLibrary.open(name);
    return null;
  } catch (_) {
    return '$name is not on the library path, real backups were NOT tested';
  }
}();

final _libraries = <Directory>[];

/// A library must not be inside the app directories.
Directory createLibrary() {
  _libraries.add(Directory.systemTemp.createTempSync('pica-library-'));
  return _libraries.last;
}

/// After the download manager was disposed. A file that is still open is a
/// fault, and must not be hidden by trying again.
Future<void> deleteLibraries() async {
  await DownloadManager().idle;
  final libraries = _libraries.toList();
  _libraries.clear();
  for (final library in libraries) {
    if (library.existsSync()) library.deleteSync(recursive: true);
  }
}

/// Waits for [done] however long the computer needs. The limit only ends a test
/// that would never finish.
Future<void> until(bool Function() done) async {
  final watch = Stopwatch()..start();
  while (!done()) {
    if (watch.elapsed > const Duration(minutes: 1)) fail('Never happened');
    await Future.delayed(const Duration(milliseconds: 20));
  }
}

/// What a device knows after it starts for the first time.
void resetSync() {
  final file = File('${App.dataPath}/webdav_sync.json');
  if (file.existsSync()) file.deleteSync();
  Webdav.reset();
}

String? get syncProblem => Webdav.problem;

/// Points all app directories to a new temporary directory.
Future<Directory> initTestApp() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final root = Directory.systemTemp.createTempSync('pica-safety-');
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows, () => DynamicLibrary.open('winsqlite3.dll'));
  }
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => root.path);
  SharedPreferences.setMockInitialValues({});
  appdata.settings[50] = 'cn';
  await App.init();
  await AppTranslation.init();
  return root;
}

/// Keeps files in memory and only listens on this computer.
class FakeWebdav {
  final files = <String, List<int>>{};
  final directories = <String>{};
  final requests = <String>[];

  /// Called before a request is answered.
  void Function(String request)? onRequest;

  /// offline, denied, put, short, move, conflict, verify, delete, get or
  /// corrupt
  String failure = '';

  /// Servers do not have to tell these.
  bool sizes = true, tags = true;
  late HttpServer _server;

  String get url => 'http://127.0.0.1:${_server.port}';

  String get config => '$url;user;secret;/';

  Iterable<String> get writes =>
      requests.where((r) => !r.startsWith(RegExp('PROPFIND|OPTIONS|GET')));

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  String _tag(String name) => '"${md5.convert(files[name] ?? [])}"';

  String _prop(String name) => '<d:response><d:href>$name</d:href>'
      '<d:propstat><d:prop><d:resourcetype>'
      '${name == '/' || directories.contains(name) ? '<d:collection/>' : ''}'
      '</d:resourcetype>'
      '${tags ? '<d:getetag>${_tag(name)}</d:getetag>' : ''}'
      '${sizes ? '<d:getcontentlength>${files[name]?.length ?? 0}'
          '</d:getcontentlength>' : ''}'
      '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>';

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final response = request.response;
    requests.add('${request.method} $path');
    onRequest?.call(requests.last);
    final body = await request.expand((chunk) => chunk).toList();
    if (failure == 'offline' || failure == 'denied') {
      response.statusCode = failure == 'denied' ? 403 : 503;
      await response.close();
      return;
    }
    switch (request.method) {
      case 'PROPFIND':
        if (failure == 'verify' && requests.any((r) => r.startsWith('MOVE'))) {
          response.statusCode = 503;
          break;
        }
        response.statusCode = 207;
        response.write('<d:multistatus xmlns:d="DAV:">${_prop(path)}'
            '${path == '/' ? [
                ...files.keys,
                ...directories
              ].map(_prop).join() : ''}</d:multistatus>');
      case 'OPTIONS':
        response.statusCode = 200;
      case 'PUT':
        final short = failure == 'put' || failure == 'short';
        files[path] = short ? body.take(3).toList() : body;
        response.statusCode = failure == 'put' ? 503 : 201;
      case 'MOVE':
        final dest = Uri.parse(request.headers.value('destination')!).path;
        if (failure == 'conflict') {
          response.statusCode = 409;
        } else if (failure == 'move' ||
            files.containsKey(dest) ||
            request.headers.value('overwrite') != 'F') {
          response.statusCode = 412;
        } else {
          final data = files.remove(path)!;
          // The size stays the same.
          files[dest] = failure == 'corrupt'
              ? ([...data]..[data.length ~/ 2] ^= 1)
              : data;
          response.statusCode = 201;
        }
      case 'DELETE':
        if (failure == 'delete') {
          response.statusCode = 503;
        } else if ((request.headers.value('if-match') ?? _tag(path)) !=
            _tag(path)) {
          response.statusCode = 412;
        } else {
          files.remove(path);
          directories.remove(path);
          response.statusCode = 204;
        }
      case 'GET':
        final data = files[path]!;
        if (failure == 'get') {
          // Drop the connection in the middle of the file.
          final socket = await response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 200 OK\r\n'
              'content-length: ${data.length}\r\n\r\n');
          socket.add(data.sublist(0, data.length ~/ 2));
          await socket.flush();
          socket.destroy();
          return;
        }
        response.add(data);
      default:
        response.statusCode = 405;
    }
    await response.close();
  }
}
