import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show DioException, InterceptorsWrapper;
import 'package:dio/io.dart';
import 'package:flutter/material.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:pica_comic/tools/zip_check.dart';
import 'package:webdav_client/webdav_client.dart' as dav;

import '../base.dart';

/// What this device knows about the backups in the cloud. It is only stored
/// locally. Without it nothing is deleted and backups are merged again.
class SyncState {
  final File file;

  /// Hash of the address that everything below belongs to.
  String location = '';

  /// Name and identity of the backups that were merged completely, or whose
  /// data is part of one that was.
  Map<String, String> seen = {};

  /// Backups from before the first sync that were not merged. They could bring
  /// back what was deleted since, so that is up to the user. Other devices
  /// must not get to know them as merged.
  Map<String, String> deferred = {};

  /// Backups that this device uploaded. No other file is ever deleted.
  Map<String, String> own = {};

  /// Unfinished uploads of this device.
  Set<String> parts = {};

  /// There are local changes that were not uploaded yet.
  bool pending = false;

  /// How many milliseconds the clock of the server is ahead of this device.
  int clockOffset = 0;

  /// The file is from a version that merged backups without the progress and
  /// the deletions in them. Such a file has no clock. It is saved without one
  /// until [WebdavBackups._recheck] is done.
  bool outdated = false;

  SyncState(this.file) {
    try {
      if (!file.existsSync()) return;
      final json = jsonDecode(file.readAsStringSync());
      pending = json['pending'] == true;
      if (json['clock'] case final int offset) clockOffset = offset;
      final seen = Map<String, String>.from(json['seen']);
      final own = Map<String, String>.from(json['own']);
      final deferred = Map<String, String>.from(json['deferred'] ?? {});
      parts = Set.from(json['parts']);
      location = json['location'];
      this.seen = seen;
      this.own = own;
      this.deferred = deferred;
      outdated = json['clock'] is! int;
    } catch (_) {
      Log.warning('Sync', 'The sync state is not readable');
    }
  }

  void select(String address) {
    final hash = '${sha256.convert(utf8.encode(address))}';
    if (hash == location) return;
    location = hash;
    seen = {};
    own = {};
    deferred = {};
    parts = {};
    outdated = false;
  }

  /// Learn the time from a response of the server. All devices use the same
  /// server, so theirs can be compared even if their clocks are hours off.
  void readClock(String? date) {
    if (date == null) return;
    int offset;
    try {
      offset =
          HttpDate.parse(date).difference(DateTime.now()).inMilliseconds;
    } catch (_) {
      return;
    }
    const minutes = 2 * Duration.millisecondsPerMinute;
    // Not noticeable. Or so far off that nobody knows which one is wrong.
    if (offset.abs() < minutes || offset.abs() > Duration.millisecondsPerDay * 2) {
      offset = 0;
    }
    if ((offset - clockOffset).abs() < minutes) return;
    clockOffset = offset;
    save();
  }

  void save() {
    try {
      final temp = File('${file.path}.tmp');
      temp.writeAsStringSync(
          jsonEncode({
            'location': location,
            'seen': seen,
            'own': own,
            'deferred': deferred,
            'parts': parts.toList(),
            'pending': pending,
            if (!outdated) 'clock': clockOffset,
          }),
          flush: true);
      temp.renameSync(file.path);
    } catch (e) {
      Log.warning('Sync', 'Could not save the sync state (${e.runtimeType})');
    }
  }
}

enum PullResult {
  ok,

  /// There is no backup.
  empty,

  /// All new backups are damaged.
  damaged,

  /// A backup is fine, but could not be merged.
  failed,
}

class WebdavBackups {
  final dav.Client client;
  final String directory;
  final SyncState state;

  WebdavBackups(this.client, this.directory, this.state);

  /// Not saved, a damaged file is tried again after a restart.
  static final _damaged = <String>{};

  /// A newer backup could not be used by the last [pull].
  bool usedOlder = false;

  /// The newest backup of this device was deleted by something else.
  bool lostUpload = false;

  /// How many older backups the last [pull] found and did not merge.
  int newlyDeferred = 0;

  /// An older version merged the backup that [pull] is importing, see
  /// [_recheck]. If it has no clock either, there is nothing new in it.
  bool again = false;

  static int? _version(dav.File file) {
    if (file.isDir != false) return null;
    final match = RegExp(r'^(\d+)\.picadata$').firstMatch(file.name ?? '');
    return match == null ? null : int.tryParse(match[1]!);
  }

  /// Backups from the newest to the oldest. 'picadata' is the name used before
  /// versions were added.
  static List<dav.File> candidates(List<dav.File> files) => [
        ...files.where((f) => _version(f) != null).toList()
          ..sort((a, b) => _version(b)!.compareTo(_version(a)!)),
        ...files.where((f) => f.isDir == false && f.name == 'picadata'),
      ];

  /// Null if the server did not tell. The client uses 0 then.
  static int? _size(dav.File file) => file.size == 0 ? null : file.size;

  static String _identity(dav.File file) => '${file.size}|${file.eTag ?? ''}|'
      '${file.mTime?.toUtc().toIso8601String() ?? ''}';

  static String _againIdentity(dav.File file) => 'again ${_identity(file)}';

  bool _isKnown(dav.File file) =>
      state.seen[file.name] == _identity(file) ||
      state.own[file.name] == _identity(file);

  bool _isDeferred(dav.File file) =>
      state.deferred[file.name] == _identity(file);

  void _setSeen(dav.File file) {
    state.seen[file.name!] = _identity(file);
    state.deferred.remove(file.name);
  }

  /// After an update, merge the known backups of the last day once more. Those
  /// before could bring back what was deleted since, like in the first sync.
  void _recheck(List<dav.File> backups) {
    if (!state.outdated || backups.isEmpty) return;
    final newest = _version(backups.first) ?? 0;
    for (final file in backups) {
      final version = _version(file);
      if (version == null || version < newest - 86400) continue;
      // No file has this identity. The name stays, this is not a first sync.
      if (state.seen[file.name] == _identity(file)) {
        state.seen[file.name!] = _againIdentity(file);
      }
    }
    state.outdated = false;
    state.save();
  }

  String _key(dav.File file) =>
      '${state.location}/${file.name}|${_identity(file)}';

  /// Get backups from the newest to the oldest.
  ///
  /// [import] returns the app data of a backup. It throws a [FormatException]
  /// if the backup is damaged, then the previous one is used.
  ///
  /// Without [restore] everything that is new gets merged. With it only the
  /// newest usable backup is imported, even if it was merged before.
  ///
  /// The first time only backups of the last day are merged, the others are
  /// deferred until this is called with [older].
  Future<PullResult> pull(Future<Map<String, dynamic>> Function(String) import,
      {bool restore = false, bool older = false, String? local}) async {
    final path = local ?? '${App.cachePath}/picadata';
    final files = await client.readDir(directory);
    final names = {for (final file in files) file.name};
    final uploads = [
      for (final name in state.own.keys) int.parse(name.split('.').first)
    ];
    lostUpload = uploads.isNotEmpty &&
        !names.contains('${uploads.reduce(max)}.picadata');
    usedOlder = false;
    newlyDeferred = 0;
    final backups = candidates(files);
    if (backups.isEmpty) return PullResult.empty;
    _recheck(backups);
    // Other devices can replace every known backup while this one is offline.
    final firstSync =
        state.seen.isEmpty && state.own.isEmpty && state.deferred.isEmpty;
    var damaged = false;
    dav.File? newest;
    final remaining = {for (final file in backups) file.name: file};
    for (final file in backups) {
      remaining.remove(file.name);
      if (!restore) {
        if (_isKnown(file)) {
          newest ??= file;
          continue;
        }
        if (newest != null && !older && _isDeferred(file)) continue;
      }
      if (restore || older || !_damaged.contains(_key(file))) {
        await client.read2File('$directory${file.name}', path);
        final size = _size(file);
        if (size != null && size != File(path).lengthSync()) {
          throw const HttpException('Interrupted download');
        }
        again = !restore && state.seen[file.name] == _againIdentity(file);
        try {
          final data = await import(path);
          _damaged.remove(_key(file));
          _setSeen(file);
          if (restore) break;
          // Account for everything this successful import covers before any
          // subsequent I/O can persist a partial first sync.
          if (data['merged'] case final Map merged) {
            merged.forEach((name, id) {
              final previous = remaining[name];
              if (previous != null && id == _identity(previous)) {
                _setSeen(previous);
              }
            });
          }
          if (firstSync && !older && newest == null) {
            final cutoff = (_version(file) ?? 0) - 86400;
            for (final previous in remaining.values) {
              if ((_version(previous) ?? 0) < cutoff && !_isKnown(previous)) {
                state.deferred[previous.name!] = _identity(previous);
              }
            }
          }
          newest ??= file;
          continue;
        } on FormatException catch (e) {
          // Kept in the cloud, only the user can decide to delete it.
          Log.warning('Sync', 'Skipped a damaged backup (${e.message})');
          _damaged.add(_key(file));
        } catch (e) {
          Log.error('Sync', 'Could not merge a backup (${e.runtimeType})');
          // A local failure does not make this backup invalid. Applying an
          // older one could overwrite settings before the next retry.
          state.save();
          return PullResult.failed;
        }
      }
      // It does not matter when there is a newer one.
      if (newest == null) damaged = usedOlder = true;
    }
    state.seen.removeWhere((name, _) => !names.contains(name));
    state.deferred.removeWhere((name, _) => !names.contains(name));
    if (firstSync) newlyDeferred = state.deferred.length;
    state.save();
    return damaged && newest == null ? PullResult.damaged : PullResult.ok;
  }

  Future<dav.File> _find(String name, int size) async {
    // This client's readProps appends a slash, even for regular files.
    final file =
        (await client.readDir(directory)).singleWhere((f) => f.name == name);
    if (file.isDir != false || (_size(file) ?? size) != size) {
      throw const FormatException('Incomplete WebDAV backup');
    }
    return file;
  }

  /// Read [name] back and compare it with [local].
  Future<void> _compare(String name, File local) async {
    final copy = File('${local.path}.check');
    try {
      await client.read2File('$directory$name', copy.path);
      if (!await sameContent(local, copy)) {
        throw const FormatException('The uploaded backup is different');
      }
    } finally {
      if (copy.existsSync()) copy.deleteSync();
    }
  }

  /// Upload a new backup, read it back, and only then delete older ones that
  /// this device uploaded on the same day.
  ///
  /// Returns the version and whether another device uploaded something that
  /// was not merged yet.
  Future<(int, bool)> publish(
      int now, Future<String> Function(int) export) async {
    final files = await client.readDir(directory);
    // Otherwise the new one tells others that it contains them.
    _recheck(candidates(files));
    final last = files.map(_version).nonNulls.fold(0, max);
    final version = max(now, last + 1);
    final local = File(await export(version));
    zipEntries(local.path);
    final size = local.lengthSync();
    // Even older clients that split at the first dot ignore this staging name.
    final part = 'upload-$version-${Random.secure().nextInt(1 << 32)}.part';
    final name = '$version.picadata';
    state.parts.add(part);
    state.save();
    await client.writeFromFile(local.path, '$directory$part');
    if (_size(await _find(part, size)) == null) {
      // An incomplete file must not get the name of a backup.
      await _compare(part, local);
    }
    // The client would repeat a MOVE forever when it gets a conflict.
    client.c.options.validateStatus = (status) => status != 409;
    await client.rename('$directory$part', '$directory$name', false);
    final uploaded = await _find(name, size);
    await _compare(name, local);
    state.own[name] = _identity(uploaded);
    state.parts.remove(part);
    state.save();
    await _prune(version, now);
    final foreign = candidates(await client.readDir(directory)).any((f) =>
        !_isKnown(f) && !_isDeferred(f) && !_damaged.contains(_key(f)));
    return (version, foreign);
  }

  /// Only files that this device created and that were not changed since.
  Future<void> _prune(int version, int now) async {
    final List<dav.File> files;
    try {
      files = await client.readDir(directory);
    } catch (_) {
      return;
    }
    for (final file in files) {
      final old = _version(file);
      final backup = old != null &&
          old < version &&
          old ~/ 86400 == now ~/ 86400 &&
          // Without these a file that was replaced can not be recognized.
          (file.mTime != null || (file.eTag ?? '').isNotEmpty) &&
          state.own[file.name] == _identity(file);
      final part = file.isDir == false && state.parts.contains(file.name);
      if (!backup && !part) continue;
      try {
        final tag = file.eTag ?? '';
        final response = await client.c
            .req(client, 'DELETE', '$directory${file.name}',
                optionsHandler: (options) {
          // Not when it was replaced since the list was read.
          if (tag.startsWith('"')) options.headers?['if-match'] = tag;
        });
        final status = response.statusCode ?? 0;
        if (status != 404 && (status < 200 || status >= 300)) {
          throw HttpException('$status');
        }
        state.own.remove(file.name);
        state.parts.remove(file.name);
      } catch (_) {
        Log.warning('Sync', 'Could not remove an older backup');
      }
    }
    final names = {for (final file in files) file.name};
    state.own.removeWhere((name, _) => !names.contains(name));
    state.parts.removeWhere((name) => !names.contains(name));
    state.save();
  }
}

class Webdav {
  static Future<bool>? _last;

  /// Whether [exclusive] has to wait.
  static bool get isBusy => _last != null;
  static Future<bool>? _queuedUpload;
  static bool _syncing = false;
  static bool _reportedFailure = false;
  static bool _onlyDamaged = false;
  static SyncState? _state;

  static SyncState get state =>
      _state ??= SyncState(File('${App.dataPath}/webdav_sync.json'));

  /// What went wrong or needs attention in the last operation.
  static String? problem;
  static final _notices = <String>{};

  /// Replaces the import in tests.
  @visibleForTesting
  static Future<bool> Function(String)? importer;
  @visibleForTesting
  static Future<String> Function(int) exporter = (version) => exportDataToFile(
      false, '${App.cachePath}/sync.picadata',
      version: version, merged: {...state.seen, ...state.own});

  @visibleForTesting
  static void reset() {
    _syncing = _reportedFailure = _onlyDamaged = false;
    _state = problem = null;
  }

  /// All app data was cleared.
  static void forget() {
    state
      ..select('')
      ..pending = false
      ..save();
  }

  static bool _isUnconfigured(String config) {
    if (config.isEmpty) return true;
    final configs = config.split(';');
    return configs.length == 4 && configs.first.trim().isEmpty;
  }

  static String? _validateConfig(String config) {
    final configs = config.split(';');
    if (configs.length > 4) {
      return "WebDAV 配置无效: 地址、用户名、密码和路径不能包含分号 (;)".tl;
    }
    if (configs.length < 4) {
      return "WebDAV 配置格式无效".tl;
    }
    final url = configs.first.trim();
    if (url.isEmpty) {
      return "WebDAV 地址不能为空".tl;
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return "WebDAV 地址格式无效, 请以 http:// 或 https:// 开头".tl;
    }
    return null;
  }

  /// Validate WebDAV form fields before saving or syncing.
  static String? validateFields(
      String url, String username, String password, String path) {
    if (url.contains(';') ||
        username.contains(';') ||
        password.contains(';') ||
        path.contains(';')) {
      return "WebDAV 配置无效: 地址、用户名、密码和路径不能包含分号 (;)".tl;
    }
    return _validateConfig('${url.trim()};$username;$password;$path');
  }

  static List<String>? _parse(String config) {
    if (_validateConfig(config) != null) return null;
    final configs = config.split(';');
    configs[0] = configs[0].trim();
    return configs;
  }

  static bool get enabled => _parse(appdata.settings[45]) != null;

  /// The time in milliseconds, corrected by the clock of the server.
  static int now([DateTime? time]) =>
      (time ?? DateTime.now()).millisecondsSinceEpoch + state.clockOffset;

  /// Whether [tick] is a time, with some space for later ones.
  static bool isTick(int tick) => tick > 0 && tick < 8000000000000000;

  /// Persisted, so that changes made offline are uploaded by a later sync.
  static void _setPending(bool value) {
    if (state.pending == value) return;
    state.pending = value;
    state.save();
  }

  static Future<Map<String, dynamic>> _import(String path,
      {bool restore = false,
      bool keepSettings = false,
      bool again = false}) async {
    if (importer == null) {
      return importBackup(path,
          restore: restore,
          keepSettings: keepSettings,
          again: again,
          onNotice: _notices.add);
    }
    if (!await importer!(path)) throw StateError('Import failed');
    return {};
  }

  static Future<bool> _run(String? config, bool upload,
      {bool older = false}) async {
    final raw = config ?? appdata.settings[45];
    if (config == null && _isUnconfigured(raw)) {
      problem = null;
      return true;
    }
    final validationError = _validateConfig(raw);
    if (validationError != null) {
      problem = validationError;
      return false;
    }
    final configs = _parse(raw)!;
    String? issue;
    _notices.clear();
    try {
      if (!configs[3].endsWith('/') && !configs[3].endsWith('\\')) {
        configs[3] += '/';
      }
      state.select('${configs[0]};${configs[1]};${configs[3]}');
      // The send and receive timeouts limit the whole transfer.
      final client =
          dav.newClient(configs[0], user: configs[1], password: configs[2])
            ..setConnectTimeout(8000)
            ..setSendTimeout(300000)
            ..setReceiveTimeout(300000);
      // Keep existing self-signed IP servers usable only for this configured
      // endpoint. Never apply this exception to the app's other clients.
      final endpoint = Uri.parse(configs[0]);
      if (endpoint.scheme == 'https' &&
          InternetAddress.tryParse(endpoint.host)?.type == InternetAddressType.IPv4) {
        client.c.httpClientAdapter = IOHttpClientAdapter(createHttpClient: () {
          return HttpClient()
            ..badCertificateCallback = (_, host, port) =>
                host == endpoint.host && port == endpoint.port;
        });
      }
      client.c.interceptors.add(InterceptorsWrapper(onResponse: (response, next) {
        state.readClock(response.headers.value('date'));
        next.next(response);
      }));
      if (upload) client.setHeaders({'content-type': 'text/plain'});
      final backups = WebdavBackups(client, configs[3], state);
      if (!upload || config == null) {
        final restore = config != null;
        // Local settings are newer than those in the cloud when uploading.
        final result = await backups.pull(
            (path) => _import(path,
                restore: restore, keepSettings: upload, again: backups.again),
            restore: restore,
            older: older);
        _onlyDamaged = result == PullResult.damaged;
        if (!restore && backups.lostUpload) _setPending(true);
        issue = switch (result) {
          PullResult.ok when backups.usedOlder => "最新的云端备份不可用, 已使用较早的一份".tl,
          PullResult.ok => null,
          PullResult.empty => restore ? "云端没有备份".tl : null,
          PullResult.damaged => "云端备份已损坏, 文件已保留".tl,
          PullResult.failed => "云端备份合并失败, 文件已保留, 稍后会重试".tl,
        };
        if (backups.newlyDeferred > 0) {
          _notices.add("${"云端有较早的备份未合并, 可在数据同步设置中处理".tl}: "
              "${state.deferred.length}");
        } else if (older && state.deferred.isNotEmpty) {
          _notices.add("${"仍有较早的备份未能合并, 文件已保留".tl}: "
              "${state.deferred.length}");
        }
        if (!upload) {
          return result == PullResult.ok ||
              (result == PullResult.empty && !restore);
        }
        if (result == PullResult.failed) return false;
      }
      final (version, foreign) = await backups.publish(
          Webdav.now() ~/ 1000, exporter);
      if (_queuedUpload == null) _setPending(false);
      appdata.settings[46] = version.toString();
      await appdata.updateSettings(false);
      // Another device uploaded at the same time, merge its backup too.
      if (foreign && config == null) uploadData();
      return true;
    } catch (e) {
      final code = e is DioException ? e.response?.statusCode : null;
      issue = code == 401 || code == 403
          ? "云端拒绝访问, 请检查账号和密码".tl
          : code != null
              ? "${"云端返回错误, 原有备份已保留".tl} ($code)"
              : e is DioException || e is HttpException || e is SocketException
                  ? "无法连接云端, 请检查网络".tl
                  : "同步出错, 原有备份已保留".tl;
      Log.error('Sync',
          'WebDAV ${upload ? "upload" : "download"} failed (${_describe(e)})');
      return false;
    } finally {
      final messages = [if (issue != null) issue, ..._notices];
      problem = messages.isEmpty ? null : messages.join('\n');
    }
  }

  /// The url and the headers of a request must not get into the log.
  static String _describe(Object e) => e is DioException
      ? '${e.type.name} ${e.response?.statusCode ?? ''}'.trim()
      : e is FormatException
          ? e.message
          : '${e.runtimeType}';

  /// Completes when no import or export is running or waiting.
  @visibleForTesting
  static Future<void> get idle async {
    while (_last != null) {
      await _last;
      await Future.delayed(Duration.zero); // it is reset right afterwards
    }
  }

  /// Run after all imports and exports that were started before.
  static Future<T> exclusive<T>(Future<T> Function() run) {
    final task = (_last ?? Future.value(true)).then((_) => run());
    final last = task.then((_) => true, onError: (_) => false);
    _last = last;
    last.whenComplete(() {
      if (_last == last) _last = null;
    });
    return task;
  }

  /// Sync current data to webdav server. Return true if success.
  ///
  /// With [config], the user wants to upload the local data as it is. Without
  /// it, new backups of other devices are merged first.
  static Future<bool> uploadData([String? config]) {
    if (config != null) return exclusive(() => _run(config, true));
    if (_isUnconfigured(appdata.settings[45])) return Future.value(true);
    if (_validateConfig(appdata.settings[45]) != null) {
      return exclusive(() => _run(null, true));
    }
    _setPending(true);
    // Coalesce automatic uploads while one runs.
    return _queuedUpload ??= exclusive(() {
      _queuedUpload = null;
      return _run(null, true);
    });
  }

  /// With [config], the user wants to restore the newest backup. Without it,
  /// new backups are merged. Never uploads anything.
  static Future<bool> downloadData([String? config]) =>
      exclusive(() => _run(config, false));

  /// Also merge the backups that the first sync left out.
  static Future<bool> mergeOlder() =>
      exclusive(() => _run(null, false, older: true));

  static void syncData({bool manual = false}) async {
    if (_syncing || _isUnconfigured(appdata.settings[45])) return;
    _syncing = true;
    // Report a problem once, later attempts stay silent until one succeeds.
    final show = manual || !_reportedFailure;
    final controller = show
        ? showLoadingDialog(
            App.globalContext!,
            barrierDismissible: false,
            allowCancel: true,
            message: "同步数据中".tl,
            cancelButtonText: "隐藏".tl,
          )
        : null;
    var res = await downloadData();
    for (int i = 1;
        !res && !_onlyDamaged && _parse(appdata.settings[45]) != null && i < 3;
        i++) {
      await Future.delayed(Duration(seconds: i));
      res = await downloadData();
    }
    final reason = problem;
    await Future.delayed(const Duration(milliseconds: 50));
    controller?.close();
    _syncing = false;
    _reportedFailure = !res;
    // A damaged backup is kept, uploading a good one is safe.
    if ((res || _onlyDamaged) && state.pending) uploadData();
    if (show && reason != null) {
      showToast(
        message: res ? reason : "${"同步失败，稍后可重试".tl}\n$reason",
        trailing: Button.icon(
          onPressed: () => syncData(manual: true),
          icon: const Icon(Icons.refresh),
        ),
      );
    }
  }
}
