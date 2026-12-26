import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import '../fake_webdav.dart';

export '../fake_webdav.dart';

/// Picker stub for manual `importData()` calls.
class TestFilePicker extends FileSelectorPlatform {
  final String? path;

  TestFilePicker(this.path);

  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async =>
      path == null ? null : XFile(path!);
}

/// Wraps [FakeWebdav] without modifying `test/fake_webdav.dart`, adding
/// transport-level fault injection (socket resets mid-PUT, chunked mid-GET
/// drops without Content-Length, custom Date headers, and request hooks).
class ExtendedFakeWebdav {
  final FakeWebdav inner = FakeWebdav();
  late HttpServer _proxy;
  final HttpClient _client = HttpClient();

  /// Extra fault modes beyond [FakeWebdav.failure]:
  /// - `drop_put`: destroy TCP socket during PUT upload
  /// - `drop_get_chunked`: stream half of GET without Content-Length and reset
  String extraFailure = '';

  /// Optional simulated server clock for HTTP `Date` response header.
  DateTime? serverDate;

  /// Optional async hook executed before forwarding each request to [inner].
  FutureOr<void> Function(HttpRequest request)? onBeforeRequest;

  Map<String, List<int>> get files => inner.files;
  Set<String> get directories => inner.directories;
  List<String> get requests => inner.requests;
  Iterable<String> get writes => inner.writes;

  String get failure => inner.failure;
  set failure(String v) => inner.failure = v;

  bool get sizes => inner.sizes;
  set sizes(bool v) => inner.sizes = v;

  bool get tags => inner.tags;
  set tags(bool v) => inner.tags = v;

  void Function(String request)? get onRequest => inner.onRequest;
  set onRequest(void Function(String request)? fn) => inner.onRequest = fn;

  String get url => 'http://127.0.0.1:${_proxy.port}';
  String get config => '$url;user;secret;/';

  Future<void> start() async {
    await inner.start();
    _proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _proxy.listen(_handle);
  }

  Future<void> stop() async {
    _client.close(force: true);
    await _proxy.close(force: true);
    await inner.stop();
  }

  Future<void> _handle(HttpRequest request) async {
    await onBeforeRequest?.call(request);
    final path = request.uri.path;

    if (extraFailure == 'drop_put' && request.method == 'PUT') {
      inner.requests.add('PUT $path');
      // Consume partial request body then drop the socket abruptly.
      await request.take(1).drain<void>();
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
      return;
    }

    if (extraFailure == 'drop_get_chunked' && request.method == 'GET') {
      inner.requests.add('GET $path');
      final data = inner.files[path];
      if (data == null) {
        request.response.statusCode = 404;
        await request.response.close();
        return;
      }
      final half = data.sublist(0, data.length ~/ 2);
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.write('HTTP/1.1 200 OK\r\n'
          'transfer-encoding: chunked\r\n\r\n'
          '${half.length.toRadixString(16)}\r\n');
      socket.add(half);
      socket.write('\r\n');
      await socket.flush();
      socket.destroy();
      return;
    }

    // Forward to inner FakeWebdav.
    final targetUri = Uri.parse('${inner.url}${request.uri}');
    final body = await request.expand((chunk) => chunk).toList();
    final upstreamReq = await _client.openUrl(request.method, targetUri);
    request.headers.forEach((name, values) {
      final lower = name.toLowerCase();
      if (lower == 'host' || lower == 'content-length') return;
      if (lower == 'destination') {
        for (final v in values) {
          final parsed = Uri.parse(v);
          upstreamReq.headers.add(name, '${inner.url}${parsed.path}');
        }
        return;
      }
      for (final v in values) {
        upstreamReq.headers.add(name, v);
      }
    });
    if (body.isNotEmpty) {
      upstreamReq.contentLength = body.length;
      upstreamReq.add(body);
    }

    try {
      final upstreamRes = await upstreamReq.close();
      final resBytes = await upstreamRes.expand((c) => c).toList();
      request.response.statusCode = upstreamRes.statusCode;
      upstreamRes.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower == 'transfer-encoding' || lower == 'content-length') return;
        for (final v in values) {
          request.response.headers.add(name, v);
        }
      });
      if (serverDate != null) {
        request.response.headers.date = serverDate!.toUtc();
      }
      request.response.contentLength = resBytes.length;
      request.response.add(resBytes);
      await request.response.close();
    } on HttpException {
      // Inner FakeWebdav intentionally dropped socket (e.g. failure == 'get').
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
    } on SocketException {
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
    }
  }
}

/// Captures exact byte contents of every regular file under [dir], keyed by
/// forward-slash relative path.
Map<String, Uint8List> snapshotDir(Directory dir, {bool skipTmp = false}) {
  if (!dir.existsSync()) return {};
  final base = dir.path.replaceAll('\\', '/');
  final result = <String, Uint8List>{};
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    final norm = entity.path.replaceAll('\\', '/');
    final rel = norm.startsWith('$base/') ? norm.substring(base.length + 1) : norm;
    if (skipTmp && rel.startsWith('.pica-')) continue;
    result[rel] = entity.readAsBytesSync();
  }
  return result;
}

/// Verifies [dir] contains the exact same file set and byte-for-byte content as
/// [expected].
void expectDirBytesEqual(
  Directory dir,
  Map<String, Uint8List> expected, {
  String? reason,
  bool skipTmp = false,
}) {
  final actual = snapshotDir(dir, skipTmp: skipTmp);
  expect(
    actual.keys.toList()..sort(),
    expected.keys.toList()..sort(),
    reason: '${reason ?? 'directory files mismatch'}: actual=${actual.keys}, expected=${expected.keys}',
  );
  for (final entry in expected.entries) {
    expect(
      actual[entry.key],
      entry.value,
      reason: '${reason ?? 'file bytes mismatch'} at ${entry.key}',
    );
  }
}

/// Unpack a zip in a short-lived isolate (required by `zip_flutter`).
Future<void> unpackZip(String zipPath, String outDir) =>
    Isolate.run(() => ZipFile.openAndExtract(zipPath, outDir));

/// Repack a zip after mutating files inside the unpacked directory.
Future<Uint8List> repackZip(
  Directory scratch,
  Uint8List zipBytes,
  void Function(Directory unpacked) mutate,
) async {
  final work = scratch.createTempSync('repack-');
  try {
    final src = File('${work.path}/in.zip')..writeAsBytesSync(zipBytes);
    final unpacked = Directory('${work.path}/unpacked')..createSync();
    await unpackZip(src.path, unpacked.path);
    mutate(unpacked);
    final out = File('${work.path}/out.zip');
    final z = ZipFile.open(out.path);
    for (final f in unpacked.listSync(recursive: true).whereType<File>()) {
      final rel = f.path.substring(unpacked.path.length + 1).replaceAll('\\', '/');
      z.addFile(rel, f.path);
    }
    z.close();
    return out.readAsBytesSync();
  } finally {
    work.deleteSync(recursive: true);
  }
}

/// Flip a byte inside a specific zip entry's compressed payload while keeping
/// the EOCD and earlier entries intact (produces CRC error on that entry).
Uint8List corruptZipEntryPayload(Uint8List zipBytes, String entryName) {
  final copy = Uint8List.fromList(zipBytes);
  final needle = ascii.encode(entryName);
  var off = -1;
  for (int i = 30; i <= copy.length - needle.length; i++) {
    // Verify local file header signature PK\x03\x04 at i - 30.
    if (copy[i - 30] != 0x50 ||
        copy[i - 29] != 0x4b ||
        copy[i - 28] != 0x03 ||
        copy[i - 27] != 0x04) {
      continue;
    }
    var match = true;
    for (int j = 0; j < needle.length; j++) {
      if (copy[i + j] != needle[j]) {
        match = false;
        break;
      }
    }
    if (match) {
      off = i;
      break;
    }
  }
  if (off < 30) {
    throw StateError('Entry $entryName not found in zip');
  }
  final header = off - 30;
  final extraLen = copy[header + 28] + copy[header + 29] * 256;
  final dataOffset = off + needle.length + extraLen + 2;
  copy[dataOffset] ^= 0xff;
  return copy;
}

/// Create a valid SQLite database containing only an unrelated table.
Uint8List otherDatabaseBytes(Directory scratch, [String name = 'other.db']) {
  final file = File('${scratch.path}/$name');
  if (file.existsSync()) file.deleteSync();
  final db = sqlite3.open(file.path);
  try {
    db.execute('CREATE TABLE unrelated (id INT PRIMARY KEY);');
  } finally {
    db.dispose();
  }
  final bytes = file.readAsBytesSync();
  file.deleteSync();
  return bytes;
}

/// Create a History entry with configurable fields.
History makeHistory(
  String target, {
  int ep = 1,
  int page = 1,
  Set<int> readEpisode = const {1},
  int maxPage = 20,
  DateTime? time,
  String? title,
}) =>
    History(
      HistoryType.picacg,
      time ?? DateTime.fromMillisecondsSinceEpoch(1700000000000),
      title ?? 'title $target',
      'author',
      'cover',
      ep,
      page,
      target,
      Set<int>.from(readEpisode),
      maxPage,
    );

/// Create a FavoriteItem with configurable fields.
FavoriteItem makeFavorite(
  String target, {
  int type = 0,
  String? name,
  String time = '2024-01-01 00:00:00',
}) =>
    FavoriteItem.fromJson({
      'name': name ?? 'name $target',
      'author': 'author',
      'type': type,
      'tags': ['tag'],
      'target': target,
      'coverPath': 'cover',
      'time': time,
    });

/// Copies all tables/pages of a SQLite file at [fromPath] into [toPath] using
/// SQLite's Online Backup API, preserving arbitrary schemas (including future
/// tables or columns).
Future<void> backupSqliteFile(String fromPath, String toPath) async {
  final src = sqlite3.open(fromPath);
  try {
    final dst = sqlite3.open(toPath);
    try {
      await src.backup(dst).drain<void>();
    } finally {
      dst.dispose();
    }
  } finally {
    src.dispose();
  }
}

/// Represents one independent device backed by its own temporary data directory
/// and download library directory.
class DeviceSlot {
  final String name;
  final Directory dataDir;
  final Directory downloadDir;
  Map<String, Object> prefs = {};

  DeviceSlot(this.name, this.dataDir, this.downloadDir);

  File get historyDbFile => File('${dataDir.path}/history.db');
  File get favoritesDbFile => File('${dataDir.path}/local_favorite.db');
  File get cookiesDbFile => File('${dataDir.path}/cookies.db');
  File get syncStateFile => File('${dataDir.path}/webdav_sync.json');

  /// Inspect a history row directly from this device's own `history.db`.
  Map<String, Object?>? readHistoryRow(String target) {
    if (!historyDbFile.existsSync()) return null;
    final db = sqlite3.open(historyDbFile.path, mode: OpenMode.readOnly);
    try {
      final rows = db.select('SELECT * FROM history WHERE target = ?', [target]);
      if (rows.isEmpty) return null;
      final row = rows.first;
      return {for (final col in row.keys) col: row[col]};
    } finally {
      db.dispose();
    }
  }

  /// Parse `readEpisode` from this device's own `history.db`.
  Set<int> readHistoryEpisodes(String target) {
    final row = readHistoryRow(target);
    if (row == null) return {};
    final raw = (row['readEpisode'] ?? '').toString().trim();
    if (raw.isEmpty) return {};
    final cleaned = raw.startsWith('[') && raw.endsWith(']')
        ? raw.substring(1, raw.length - 1)
        : raw;
    return {
      for (final part in cleaned.split(','))
        if (part.trim().isNotEmpty) int.parse(part.trim()),
    };
  }

  /// Check whether a comic exists in a folder in this device's own
  /// `local_favorite.db`.
  bool hasFavoriteInDb(String folder, String target, [int type = 0]) {
    if (!favoritesDbFile.existsSync()) return false;
    final db = sqlite3.open(favoritesDbFile.path, mode: OpenMode.readOnly);
    try {
      final tables = db
          .select("SELECT name FROM sqlite_master WHERE type='table';")
          .map((r) => r['name'] as String)
          .toList();
      final match = tables
          .where((t) => t.toLowerCase() == folder.toLowerCase())
          .firstOrNull;
      if (match == null) return false;
      final rows = db.select(
        'SELECT 1 FROM "${match.replaceAll('"', '""')}" WHERE target = ? AND type = ?',
        [target, type],
      );
      return rows.isNotEmpty;
    } finally {
      db.dispose();
    }
  }

  /// Returns all comic targets in [folder] in this device's own
  /// `local_favorite.db`.
  Set<String> listFavoritesInDb(String folder) {
    if (!favoritesDbFile.existsSync()) return {};
    final db = sqlite3.open(favoritesDbFile.path, mode: OpenMode.readOnly);
    try {
      final tables = db
          .select("SELECT name FROM sqlite_master WHERE type='table';")
          .map((r) => r['name'] as String)
          .toList();
      final match = tables
          .where((t) => t.toLowerCase() == folder.toLowerCase())
          .firstOrNull;
      if (match == null) return {};
      return {
        for (final row
            in db.select('SELECT target FROM "${match.replaceAll('"', '""')}"'))
          row['target'] as String,
      };
    } finally {
      db.dispose();
    }
  }
}

/// Coordinates switching the process-wide singletons cleanly between two
/// completely separate temporary device directories ([deviceA] and [deviceB]).
///
/// Every file in `App.dataPath` (including arbitrary future tables/files added
/// by new features) is preserved per device using SQLite online backup + file
/// mirroring.
class TwoDeviceCluster {
  final Directory workspace;
  late final DeviceSlot deviceA;
  late final DeviceSlot deviceB;
  DeviceSlot? _active;

  static const _managedDbNames = {
    'history.db',
    'history.db-journal',
    'history.db-wal',
    'history.db-shm',
    'local_favorite.db',
    'local_favorite.db-journal',
    'local_favorite.db-wal',
    'local_favorite.db-shm',
    'cookies.db',
    'cookies.db-journal',
    'cookies.db-wal',
    'cookies.db-shm',
  };

  static const _skipRootNames = {
    'download',
    'import_staging',
    'dataTemp',
    'cache',
    'cache.db',
    'cache.db-journal',
    'log.txt',
    'appdata',
  };

  TwoDeviceCluster._(this.workspace) {
    deviceA = DeviceSlot(
      'deviceA',
      Directory('${workspace.path}/deviceA_data')..createSync(recursive: true),
      Directory('${workspace.path}/deviceA_download')..createSync(recursive: true),
    );
    deviceB = DeviceSlot(
      'deviceB',
      Directory('${workspace.path}/deviceB_data')..createSync(recursive: true),
      Directory('${workspace.path}/deviceB_download')..createSync(recursive: true),
    );
  }

  /// Initializes both devices with fresh empty databases and isolated download
  /// directories. Requires `initTestApp()`, `SingleInstanceCookieJar`,
  /// `HistoryManager().init()`, and `LocalFavoritesManager().init()` to have
  /// been called once in `setUpAll`.
  static Future<TwoDeviceCluster> create() async {
    final workspace = Directory.systemTemp.createTempSync('pica-two-devices-');
    final cluster = TwoDeviceCluster._(workspace);
    await cluster._initializeBlankSlot(cluster.deviceA);
    await cluster._initializeBlankSlot(cluster.deviceB);
    return cluster;
  }

  Future<void> _initializeBlankSlot(DeviceSlot slot) async {
    // Create clean empty SQLite DBs with the standard app schema.
    final histDb = sqlite3.open(slot.historyDbFile.path);
    histDb.execute('''
      CREATE TABLE IF NOT EXISTS history (
        target text primary key,
        title text,
        subtitle text,
        cover text,
        time int,
        type int,
        ep int,
        page int,
        readEpisode text,
        max_page int,
        finished int
      );
      CREATE TABLE IF NOT EXISTS image_favorites (
        id text,
        cover text,
        title text,
        ep int,
        page int,
        other text,
        primary key (id, ep, page)
      );
    ''');
    histDb.dispose();

    final favDb = sqlite3.open(slot.favoritesDbFile.path);
    favDb.execute('''
      CREATE TABLE IF NOT EXISTS folder_sync (
        folder_name text primary key,
        time TEXT,
        key TEXT,
        sync_data TEXT
      );
      CREATE TABLE IF NOT EXISTS folder_order (
        folder_name text primary key,
        order_value int
      );
    ''');
    favDb.dispose();

    final cookieDb = sqlite3.open(slot.cookiesDbFile.path);
    cookieDb.execute('''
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
    cookieDb.dispose();

    Directory('${slot.dataDir.path}/comic_source').createSync(recursive: true);
    final freshAppdata = Appdata()
      ..settings[22] = slot.downloadDir.path
      ..settings[50] = 'cn'
      ..settings[82] = '000000000000';
    File('${slot.dataDir.path}/settings')
        .writeAsStringSync(jsonEncode(freshAppdata.settings));
    slot.prefs = {
      'search': <String>[],
      'favoriteTags': <String>[],
      'blockingKeyword': <String>[],
      'firstUse': List<String>.from(freshAppdata.firstUse),
    };
  }

  /// Flush the currently active device's live state back into its own dataDir.
  Future<void> flushActive() async {
    final slot = _active;
    if (slot == null) return;
    // Drain any fire-and-forget Webdav.uploadData() triggered by addHistory/addComic.
    await Webdav.exclusive(() async {});
    await appdata.writeData(false);
    await appdata.writeHistory();
    slot.prefs = {
      'search': List<String>.from(appdata.searchHistory),
      'favoriteTags': appdata.favoriteTags.toList(),
      'blockingKeyword': List<String>.from(appdata.blockingKeyword),
      'firstUse': List<String>.from(appdata.firstUse),
    };

    await backupSqliteFile('${App.dataPath}/history.db', slot.historyDbFile.path);
    await backupSqliteFile(
        '${App.dataPath}/local_favorite.db', slot.favoritesDbFile.path);

    final jar = SingleInstanceCookieJar.instance;
    jar?.dispose();
    try {
      final liveCookies = File('${App.dataPath}/cookies.db');
      if (liveCookies.existsSync()) {
        liveCookies.copySync(slot.cookiesDbFile.path);
      }
    } finally {
      jar?.init();
    }

    _mirrorNonDbFiles(Directory(App.dataPath), slot.dataDir);
  }

  /// Switch active runtime state to [slot], run [action], and flush changes
  /// back to [slot]'s own temporary data directory so assertions can inspect
  /// `slot.historyDbFile` and `slot.favoritesDbFile` directly.
  Future<T> on<T>(DeviceSlot slot, Future<T> Function() action) async {
    if (_active != slot) {
      await flushActive();
      await _mount(slot);
    }
    try {
      return await action();
    } finally {
      await flushActive();
    }
  }

  Future<void> _mount(DeviceSlot slot) async {
    DownloadManager().dispose();
    Webdav.reset();

    await backupSqliteFile(slot.historyDbFile.path, '${App.dataPath}/history.db');
    HistoryManager().updateCache();

    await backupSqliteFile(
        slot.favoritesDbFile.path, '${App.dataPath}/local_favorite.db');

    final jar = SingleInstanceCookieJar.instance;
    jar?.dispose();
    try {
      if (slot.cookiesDbFile.existsSync()) {
        slot.cookiesDbFile.copySync('${App.dataPath}/cookies.db');
      }
    } finally {
      jar?.init();
    }

    _mirrorNonDbFiles(slot.dataDir, Directory(App.dataPath));

    SharedPreferences.setMockInitialValues(
      Map<String, Object>.from(slot.prefs),
    );
    appdata = Appdata();
    appdata.settings[50] = 'cn';
    await appdata.readData();
    appdata.settings[22] = slot.downloadDir.path;
    appdata.settings[50] = 'cn';
    appdata.settings[82] = '000000000000';
    await DownloadManager().init();
    _active = slot;
  }

  void _mirrorNonDbFiles(Directory from, Directory to) {
    // Clean old mirrored entries in destination (excluding managed DBs & system dirs).
    for (final entity in to.listSync(followLinks: false)) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (_managedDbNames.contains(name) || _skipRootNames.contains(name)) {
        continue;
      }
      entity.deleteSync(recursive: true);
    }
    // Copy entries from source.
    for (final entity in from.listSync(followLinks: false)) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (_managedDbNames.contains(name) || _skipRootNames.contains(name)) {
        continue;
      }
      if (entity is File) {
        entity.copySync('${to.path}/$name');
      } else if (entity is Directory) {
        _copyDirRecursive(entity, Directory('${to.path}/$name'));
      }
    }
  }

  void _copyDirRecursive(Directory src, Directory dst) {
    dst.createSync(recursive: true);
    for (final entity in src.listSync(followLinks: false)) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (entity is File) {
        entity.copySync('${dst.path}/$name');
      } else if (entity is Directory) {
        _copyDirRecursive(entity, Directory('${dst.path}/$name'));
      }
    }
  }

  Future<void> dispose() async {
    DownloadManager().dispose();
    Webdav.reset();
    _active = null;
    for (int i = 0; workspace.existsSync(); i++) {
      try {
        workspace.deleteSync(recursive: true);
      } on FileSystemException {
        if (i == 20) break;
        await Future.delayed(const Duration(milliseconds: 50));
      }
    }
  }
}
