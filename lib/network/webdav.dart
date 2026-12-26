import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart' show DioException;
import 'package:flutter/material.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:webdav_client/webdav_client.dart' as dav;

import '../base.dart';

class WebdavBackups {
  final dav.Client client;
  final String directory;

  WebdavBackups(this.client, this.directory);

  static int? _version(dav.File file) {
    if (file.isDir == true) return null;
    final match = RegExp(r'^(\d+)\.picadata$').firstMatch(file.name ?? '');
    return match == null ? null : int.tryParse(match[1]!);
  }

  /// Backups from the newest to the oldest. 'picadata' is the name used before
  /// versions were added.
  static List<dav.File> candidates(List<dav.File> files) => [
        ...files.where((f) => _version(f) != null).toList()
          ..sort((a, b) => _version(b)!.compareTo(_version(a)!)),
        ...files.where((f) => f.isDir != true && f.name == 'picadata'),
      ];

  /// zip_flutter does not report errors. The end record of a zip is written
  /// last, so a file without it was cut off.
  static bool _isComplete(File archive) {
    final size = archive.lengthSync();
    final handle = archive.openSync();
    try {
      handle.setPositionSync(max(0, size - 65557));
      final tail = handle.readSync(min(size, 65557));
      for (int i = tail.length - 22; i >= 0; i--) {
        if (tail[i] == 0x50 &&
            tail[i + 1] == 0x4b &&
            tail[i + 2] == 5 &&
            tail[i + 3] == 6 &&
            i + 22 + tail[i + 20] + 256 * tail[i + 21] == tail.length) {
          return true;
        }
      }
      return false;
    } finally {
      handle.closeSync();
    }
  }

  Future<int> publish(int now, Future<String> Function(int) export) async {
    final files = await client.readDir(directory);
    final last = files.map(_version).nonNulls.fold(0, max);
    final version = max(now, last + 1);
    final local = await export(version);
    if (!_isComplete(File(local))) throw const FormatException('Bad export');
    final size = File(local).lengthSync();
    final temp =
        '${directory}upload-$version-${Random.secure().nextInt(1 << 32)}.part';
    final finalPath = '$directory$version.picadata';
    Future<void> verify(String path) async {
      // This client's readProps appends a slash, even for regular files.
      final props = (await client.readDir(directory))
          .singleWhere((f) => '$directory${f.name}' == path);
      if (props.isDir == true || props.size != size) {
        throw const FormatException('Incomplete WebDAV backup');
      }
    }

    // Even older clients that split at the first dot ignore this staging name.
    await client.writeFromFile(local, temp);
    await verify(temp);
    // The client would repeat a MOVE forever when it gets a conflict.
    client.c.options.validateStatus = (status) => status != 409;
    await client.rename(temp, finalPath, false);
    await verify(finalPath);
    for (final file in files) {
      final old = _version(file);
      final part = RegExp(r'^upload-(\d+)-\d+\.part$').firstMatch(file.name ?? '');
      // An upload that another device is still running is younger than a day.
      final stale = part != null && int.parse(part[1]!) < now - 86400;
      if (!stale && (old == null || old ~/ 86400 != now ~/ 86400)) continue;
      try {
        await client.remove('$directory${file.name}');
      } catch (_) {
        Log.warning('Sync', 'Could not remove an older backup');
      }
    }
    return version;
  }

  /// Import the newest complete backup.
  ///
  /// [current] is the local version for an automatic sync, which has nothing to
  /// do when there is no newer backup. It is null when the user asks for one.
  Future<bool> download(String? current, Future<bool> Function(String) import,
      [String? local]) async {
    final path = local ?? '${App.cachePath}/picadata';
    for (final file in candidates(await client.readDir(directory))) {
      final version = _version(file);
      if (current != null &&
          version != null &&
          version <= (int.tryParse(current) ?? 0)) {
        return true;
      }
      await client.read2File('$directory${file.name}', path);
      final archive = File(path);
      if ((file.size ?? 0) > 0 && file.size != archive.lengthSync()) {
        throw const FormatException('Interrupted download');
      }
      if (_isComplete(archive)) return import(path);
      // Left by an interrupted upload of an older app version.
      Log.warning('Sync', 'Skipped an incomplete backup');
    }
    return current != null;
  }
}

class Webdav {
  static Future<bool>? _last;
  static Future<bool>? _queuedUpload;
  static bool _syncing = false;
  static bool _reportedFailure = false;

  /// An automatic upload replaces the newest backup, which may come from
  /// another device. It must be merged once before that is allowed.
  static bool _merged = false;

  @visibleForTesting
  static Future<bool> Function(String) importer = importData;
  @visibleForTesting
  static Future<String> Function(int) exporter = (version) =>
      exportDataToFile(false, '${App.cachePath}/sync.picadata',
          version: version);
  @visibleForTesting
  static void reset() => _merged = _syncing = _reportedFailure = false;

  static List<String>? _parse(String config) {
    final configs = config.split(';');
    return configs.length != 4 || configs.first.isEmpty ? null : configs;
  }

  /// Persisted, so that changes made offline are uploaded by a later sync.
  static void _setPending(bool value) {
    final flag = value ? '1' : '0';
    if (appdata.implicitData[4] == flag) return;
    appdata.implicitData[4] = flag;
    appdata.writeImplicitData();
  }

  static Future<bool> _run(String? config, bool upload) async {
    final configs = _parse(config ?? appdata.settings[45]);
    if (configs == null) return true;
    try {
      if (!configs[3].endsWith('/') && !configs[3].endsWith('\\')) {
        configs[3] += '/';
      }
      // The send and receive timeouts limit the whole transfer.
      final client =
          dav.newClient(configs[0], user: configs[1], password: configs[2])
            ..setConnectTimeout(8000)
            ..setSendTimeout(300000)
            ..setReceiveTimeout(300000);
      if (upload) client.setHeaders({'content-type': 'text/plain'});
      final backups = WebdavBackups(client, configs[3]);
      if (!upload || (config == null && !_merged)) {
        final current = config == null ? appdata.settings[46] : null;
        if (!await backups.download(current, importer)) return false;
        _merged = true;
        if (!upload) return true;
      }
      final version = await backups.publish(
          DateTime.now().millisecondsSinceEpoch ~/ 1000, exporter);
      _merged = true;
      if (_queuedUpload == null) _setPending(false);
      appdata.settings[46] = version.toString();
      await appdata.updateSettings(false);
      return true;
    } catch (e) {
      Log.error('Sync',
          'WebDAV ${upload ? "upload" : "download"} failed (${_describe(e)})');
      return false;
    }
  }

  /// The url and the headers of a request must not get into the log.
  static String _describe(Object e) => e is DioException
      ? '${e.type.name} ${e.response?.statusCode ?? ''}'.trim()
      : e is FormatException
          ? e.message
          : '${e.runtimeType}';

  // Serialize imports and exports. Coalesce automatic uploads while one runs.
  static Future<bool> _enqueue(Future<bool> Function() run) {
    final task = (_last ?? Future.value(true)).then((_) => run());
    _last = task;
    return task.whenComplete(() {
      if (_last == task) _last = null;
    });
  }

  /// Sync current data to webdav server. Return true if success.
  static Future<bool> uploadData([String? config]) {
    if (config != null) return _enqueue(() => _run(config, true));
    if (_parse(appdata.settings[45]) == null) return Future.value(true);
    _setPending(true);
    return _queuedUpload ??= _enqueue(() {
      _queuedUpload = null;
      return _run(null, true);
    });
  }

  static Future<bool> downloadData([String? config]) =>
      _enqueue(() => _run(config, false));

  static void syncData({bool manual = false}) async {
    if (_syncing || _parse(appdata.settings[45]) == null) return;
    _syncing = true;
    // Report an outage once, later attempts stay silent until one succeeds.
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
    for (int i = 1; !res && i < 3; i++) {
      await Future.delayed(Duration(seconds: i));
      res = await downloadData();
    }
    await Future.delayed(const Duration(milliseconds: 50));
    controller?.close();
    _syncing = false;
    _reportedFailure = !res;
    if (res) {
      if (appdata.implicitData[4] == '1') uploadData();
    } else if (show) {
      showToast(
        message: "同步失败，稍后可重试".tl,
        trailing: Button.icon(
          onPressed: () => syncData(manual: true),
          icon: const Icon(Icons.refresh),
        ),
      );
    }
  }
}
