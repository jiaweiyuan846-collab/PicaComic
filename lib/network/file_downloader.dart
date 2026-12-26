import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:pica_comic/network/http_client.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/io_extensions.dart';

class _UseSingleStream implements Exception {
  const _UseSingleStream();
}

class FileDownloader {
  final String url;
  final String savePath;
  final String? proxy;
  final int maxConcurrent;

  FileDownloader(this.url, this.savePath, this.proxy, {this.maxConcurrent = 4});

  static const _statusInterval = Duration(seconds: 1);
  static const _bufferSize = 64 * 1024;
  static final _contentRangePattern =
      RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$', caseSensitive: false);

  final _dio = Dio();
  CancelToken _cancelToken = CancelToken();

  int _currentBytes = 0;
  int _lastBytes = 0;
  int _fileSize = 0;
  int _kChunkSize = 16 * 1024 * 1024;
  bool _canceled = false;
  bool _statusDirty = false;
  DateTime _lastStatusWrite = DateTime.fromMillisecondsSinceEpoch(0);

  RandomAccessFile? _file;
  Timer? _timer;
  Future<void> _writeChain = Future.value();
  Future<void>? _running;
  List<_DownloadBlock> _blocks = [];

  File get _statusFile => File("$savePath.download");
  File get _statusTempFile => File("$savePath.download.tmp");
  File get _partFile => File("$savePath.part");

  Stream<DownloadingStatus> start() {
    setProxy(proxy);
    final stream = StreamController<DownloadingStatus>();
    _running = _download(stream);
    return stream.stream;
  }

  /// The file is closed afterwards. Only [_download] does that, a second one
  /// closing it at the same time would leave it open.
  Future<void> stop() async {
    _canceled = true;
    if (!_cancelToken.isCancelled) _cancelToken.cancel("stopped");
    await _running;
  }

  Future<void> _download(StreamController<DownloadingStatus> out) async {
    try {
      await _probeSize();
      if (_canceled) return;
      if (_fileSize <= 0) {
        await _downloadSingleStream(out);
        return;
      }

      await _prepareRangedFile();
      if (_canceled) return;
      if (_currentBytes >= _fileSize) {
        await _closeFile();
        await _clearStatusFiles();
        if (!out.isClosed) {
          out.add(DownloadingStatus(_currentBytes, _fileSize, 0, true));
        }
        return;
      }

      if (!out.isClosed) out.add(DownloadingStatus(_currentBytes, _fileSize, 0));
      _startTimer(out);

      try {
        await _scheduleDownload();
      } on _UseSingleStream {
        _timer?.cancel();
        await _writeChain;
        await _closeFile();
        await File(savePath).deleteIgnoreError();
        await _clearStatusFiles();
        _statusDirty = false;
        if (_canceled) return;
        _cancelToken = CancelToken();
        await _downloadSingleStream(out, expectedLength: _fileSize);
        return;
      }

      await _writeChain;
      if (_canceled) return;
      await _closeFile();
      if (_currentBytes < _fileSize) {
        throw Exception("Download failed: Expected $_fileSize bytes, "
            "but only $_currentBytes bytes downloaded.");
      }
      _statusDirty = false;
      await _clearStatusFiles();
      if (!out.isClosed) {
        out.add(DownloadingStatus(_currentBytes, _fileSize, 0, true));
      }
    } catch (e, s) {
      await _writeChain;
      await _flushPendingStatus();
      if (!_canceled && !out.isClosed) out.addError(e, s);
    } finally {
      _timer?.cancel();
      _timer = null;
      await _writeChain;
      await _flushPendingStatus();
      await _closeFile();
      // Completes only after somebody has listened to all of it.
      if (!out.isClosed) unawaited(out.close());
    }
  }

  Future<void> _probeSize() async {
    try {
      final res = await _dio.head(url, cancelToken: _cancelToken);
      final parsed =
          int.tryParse(res.headers["content-length"]?.first.trim() ?? "");
      _fileSize = (parsed != null && parsed > 0) ? parsed : 0;
    } on DioException catch (e) {
      if (e.response?.statusCode != 405 && e.response?.statusCode != 501) {
        rethrow;
      }
      _fileSize = 0;
    }
  }

  Future<void> _prepareRangedFile() async {
    final file = File(savePath);
    await _partFile.deleteIgnoreError();
    _statusDirty = false;
    _lastStatusWrite = DateTime.fromMillisecondsSinceEpoch(0);

    if (await file.exists() &&
        file.lengthSync() == _fileSize &&
        await _tryReadStatus()) {
      _file = await file.open(mode: FileMode.append);
      await _dropMissingData();
      _currentBytes = _blocks.fold<int>(0, (sum, b) => sum + b.downloadedBytes);
      return;
    }

    await _clearStatusFiles();
    await file.deleteIgnoreError();
    await file.create(recursive: true);
    _file = await file.open(mode: FileMode.append);
    await _file!.truncate(_fileSize);

    if (_fileSize > 1024 * 1024 * 1024) {
      _kChunkSize = 64 * 1024 * 1024;
    } else if (_fileSize > 512 * 1024 * 1024) {
      _kChunkSize = 32 * 1024 * 1024;
    }
    _blocks = [
      for (var i = 0; i < _fileSize; i += _kChunkSize)
        _DownloadBlock(i, min(i + _kChunkSize, _fileSize), 0, false),
    ];
    _currentBytes = 0;
  }

  Future<void> _downloadSingleStream(
    StreamController<DownloadingStatus> out, {
    int? expectedLength,
  }) async {
    await _clearStatusFiles();
    await _partFile.deleteIgnoreError();
    _currentBytes = 0;
    _lastBytes = 0;
    var expected = expectedLength;
    var completed = false;

    await _partFile.parent.create(recursive: true);
    _file = await _partFile.open(mode: FileMode.write);
    try {
      final res = await _dio.get<ResponseBody>(
        url,
        cancelToken: _cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          headers: const {"Accept": "*/*", "Accept-Encoding": "identity"},
          preserveHeaderCase: true,
        ),
      );
      if (_canceled) return;
      final body = res.data;
      if (body == null) throw Exception("Download failed: empty response body");
      final headerLen =
          int.tryParse(res.headers["content-length"]?.first.trim() ?? "");
      if (expected == null && headerLen != null && headerLen > 0) {
        expected = headerLen;
      }

      int totalForUi() => (expected != null && expected > _currentBytes)
          ? expected
          : _currentBytes + 1;
      if (!out.isClosed) out.add(DownloadingStatus(0, totalForUi(), 0));
      _startTimer(out, totalOverride: totalForUi);

      final buffer = <int>[];
      await for (final chunk in body.stream) {
        if (_canceled) return;
        buffer.addAll(chunk);
        if (buffer.length >= _bufferSize) {
          await _file!.writeFrom(buffer);
          _currentBytes += buffer.length;
          buffer.clear();
        }
      }
      if (_canceled) return;
      if (buffer.isNotEmpty) {
        await _file!.writeFrom(buffer);
        _currentBytes += buffer.length;
      }
      if (_currentBytes <= 0) {
        throw Exception("Download failed: server returned 0 bytes");
      }
      if (expected != null && _currentBytes != expected) {
        throw Exception("Download failed: Expected $expected bytes, "
            "but only $_currentBytes bytes downloaded.");
      }

      await _file!.flush();
      await _closeFile();
      await File(savePath).deleteIgnoreError();
      await _partFile.rename(savePath);
      completed = true;
      _fileSize = _currentBytes;
      if (!out.isClosed) {
        out.add(DownloadingStatus(_currentBytes, _fileSize, 0, true));
      }
    } finally {
      await _closeFile();
      if (!completed) await _partFile.deleteIgnoreError();
    }
  }

  Future<void> _scheduleDownload() async {
    final active = <Future<void>>{};
    Object? firstError;
    StackTrace? firstStack;

    Future<void> runBlock(_DownloadBlock block) async {
      try {
        await _fetchBlock(block);
      } catch (e, s) {
        if (firstError == null ||
            (e is _UseSingleStream && firstError is! _UseSingleStream)) {
          firstError = e;
          firstStack = s;
          if (!_cancelToken.isCancelled) _cancelToken.cancel("stop blocks");
        }
      } finally {
        block.downloading = false;
      }
    }

    while (firstError == null && !_canceled) {
      if (active.length >= maxConcurrent) {
        await Future.any(active);
        continue;
      }
      final block = _blocks.firstWhereOrNull(
          (b) => !b.downloading && b.end - b.start > b.downloadedBytes);
      if (block == null) break;
      block.downloading = true;
      late final Future<void> task;
      task = runBlock(block).whenComplete(() => active.remove(task));
      active.add(task);
    }

    if (active.isNotEmpty) await Future.wait(active);
    if (firstError != null && !_canceled) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }
  }

  bool _matchesContentRange(String? header, int start, int end) {
    if (header == null) return true;
    final m = _contentRangePattern.firstMatch(header.trim());
    if (m == null) return false;
    final s = int.tryParse(m[1]!);
    final e = int.tryParse(m[2]!);
    final total = m[3]!;
    return s == start &&
        e == end &&
        (total == '*' || int.tryParse(total) == _fileSize);
  }

  Future<void> _fetchBlock(_DownloadBlock block) async {
    final rangeStart = block.start + block.downloadedBytes;
    final remaining = block.end - rangeStart;
    if (remaining <= 0) return;

    final res = await _dio.get<ResponseBody>(
      url,
      cancelToken: _cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        headers: {
          "Range": "bytes=$rangeStart-${block.end - 1}",
          "Accept": "*/*",
          "Accept-Encoding": "deflate, gzip",
        },
        preserveHeaderCase: true,
      ),
    );
    if (_canceled) return;
    final body = res.data;
    if (body == null) {
      throw Exception("Failed to download block ${block.start}-${block.end}");
    }
    final headerLen =
        int.tryParse(res.headers["content-length"]?.first.trim() ?? "");
    if (res.statusCode != 206 ||
        !_matchesContentRange(
            res.headers["content-range"]?.first, rangeStart, block.end - 1) ||
        (headerLen != null && headerLen != remaining)) {
      throw const _UseSingleStream();
    }

    var received = 0;
    var buffer = <int>[];
    await for (final data in body.stream) {
      if (_canceled) return;
      received += data.length;
      if (received > remaining) throw const _UseSingleStream();
      buffer.addAll(data);
      if (buffer.length >= _bufferSize) {
        final chunk = buffer;
        buffer = <int>[];
        await _writeBlockChunk(block, chunk);
      }
    }
    if (!_canceled && buffer.isNotEmpty) await _writeBlockChunk(block, buffer);
    if (!_canceled && block.downloadedBytes < block.end - block.start) {
      throw Exception(
          "Incomplete block ${block.start}-${block.end}: got ${block.downloadedBytes}/${block.end - block.start} bytes");
    }
  }

  Future<void> _writeBlockChunk(_DownloadBlock block, List<int> data) {
    final op = _writeChain.then((_) async {
      if (_canceled || _file == null || data.isEmpty) return;
      await _file!.setPosition(block.start + block.downloadedBytes);
      await _file!.writeFrom(data);
      block.downloadedBytes += data.length;
      _currentBytes += data.length;
      _statusDirty = true;
      if (DateTime.now().difference(_lastStatusWrite) >= _statusInterval) {
        await _writeStatus();
      }
    });
    _writeChain = op.catchError((_) {});
    return op;
  }

  Future<void> _writeStatus() async {
    await _statusTempFile.writeAsString(
        _blocks.map((e) => e.toString()).join("\n"),
        flush: true);
    await _statusTempFile.rename(_statusFile.path);
    _lastStatusWrite = DateTime.now();
    _statusDirty = false;
  }

  Future<void> _flushPendingStatus() async {
    if (!_statusDirty || _blocks.isEmpty || _file == null) return;
    try {
      await _file!.flush();
      await _writeStatus();
    } catch (_) {}
  }

  Future<bool> _tryReadStatus() async {
    if (!await _statusFile.exists()) return false;
    try {
      final lines = await _statusFile.readAsLines();
      if (lines.isEmpty) return false;
      final parsed = [for (final l in lines) _DownloadBlock.fromString(l)]
        ..sort((a, b) => a.start.compareTo(b.start));
      var cursor = 0;
      for (final b in parsed) {
        if (b.start != cursor ||
            b.end <= b.start ||
            b.end > _fileSize ||
            b.downloadedBytes < 0 ||
            b.downloadedBytes > b.end - b.start) {
          return false;
        }
        cursor = b.end;
      }
      if (cursor != _fileSize) return false;
      _blocks = parsed;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// After a crash the progress can be ahead of the data, which is then empty.
  Future<void> _dropMissingData() async {
    final file = await File(savePath).open();
    try {
      for (final block in _blocks) {
        final length = min(block.downloadedBytes, 4096);
        if (length <= 0) continue;
        await file.setPosition(block.start + block.downloadedBytes - length);
        if ((await file.read(length)).every((e) => e == 0)) {
          block.downloadedBytes = 0;
        }
      }
    } finally {
      await file.close();
    }
  }

  void _startTimer(StreamController<DownloadingStatus> out,
      {int Function()? totalOverride}) {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_canceled ||
          out.isClosed ||
          (totalOverride == null && _currentBytes >= _fileSize)) {
        timer.cancel();
        return;
      }
      out.add(DownloadingStatus(_currentBytes,
          totalOverride?.call() ?? _fileSize, _currentBytes - _lastBytes));
      _lastBytes = _currentBytes;
    });
  }

  Future<void> _closeFile() async {
    final file = _file;
    _file = null;
    try {
      await file?.close();
    } catch (_) {}
  }

  Future<void> _clearStatusFiles() async {
    await _statusFile.deleteIgnoreError();
    await _statusTempFile.deleteIgnoreError();
  }
}

class DownloadingStatus {
  final int downloadedBytes;
  final int totalBytes;
  final bool isFinished;
  final int bytesPerSecond;

  const DownloadingStatus(
      this.downloadedBytes, this.totalBytes, this.bytesPerSecond,
      [this.isFinished = false]);

  @override
  String toString() =>
      "Downloaded: $downloadedBytes/$totalBytes ${isFinished ? "Finished" : ""}";
}

class _DownloadBlock {
  final int start;
  final int end;
  int downloadedBytes;
  bool downloading;

  _DownloadBlock(this.start, this.end, this.downloadedBytes, this.downloading);

  @override
  String toString() => "$start-$end-$downloadedBytes";

  factory _DownloadBlock.fromString(String str) {
    final parts = str.split("-");
    if (parts.length != 3) throw FormatException("Invalid block: $str");
    return _DownloadBlock(
        int.parse(parts[0]), int.parse(parts[1]), int.parse(parts[2]), false);
  }
}
