import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:pica_comic/network/http_client.dart';
import 'package:pica_comic/tools/extensions.dart';

class FileDownloader {
  final String url;
  final String savePath;
  final String? proxy;
  final int maxConcurrent;

  FileDownloader(this.url, this.savePath, this.proxy,
      {this.maxConcurrent = 4});

  int _currentBytes = 0;

  int _lastBytes = 0;

  int _fileSize = 0;

  bool _unknownSize = false;

  int? _expectedStreamLength;

  final _dio = Dio();

  final _cancelToken = CancelToken();

  RandomAccessFile? _file;

  Timer? _timer;

  Future<void> _writeChain = Future.value();

  int _kChunkSize = 16 * 1024 * 1024;

  bool _canceled = false;

  List<_DownloadBlock> _blocks = [];

  File get _statusFile => File("$savePath.download");

  File get _statusTempFile => File("$savePath.download.tmp");

  File get _partFile => File("$savePath.part");

  Future<void> _writeStatus() async {
    final content = _blocks.map((e) => e.toString()).join("\n");
    await _statusTempFile.writeAsString(content, flush: true);
    await _statusTempFile.rename(_statusFile.path);
  }

  /// Reads and validates `.download`. Returns false if it is missing or corrupt.
  Future<bool> _tryReadStatus() async {
    if (!await _statusFile.exists()) {
      return false;
    }
    try {
      final lines = await _statusFile.readAsLines();
      if (lines.isEmpty) return false;
      final parsed = <_DownloadBlock>[];
      for (final line in lines) {
        if (line.trim().isEmpty) return false;
        parsed.add(_DownloadBlock.fromString(line));
      }
      parsed.sort((a, b) => a.start.compareTo(b.start));
      var cursor = 0;
      for (final block in parsed) {
        if (block.start != cursor ||
            block.end <= block.start ||
            block.end > _fileSize ||
            block.downloadedBytes < 0 ||
            block.downloadedBytes > block.end - block.start) {
          return false;
        }
        cursor = block.end;
      }
      if (cursor != _fileSize) return false;
      _blocks = parsed;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _deleteStatusFiles() async {
    for (final f in [_statusFile, _statusTempFile]) {
      if (await f.exists()) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
  }

  /// After a crash the progress can be ahead of the data, which is then empty.
  Future<void> _dropMissingData() async {
    var file = await File(savePath).open();
    try {
      for (var block in _blocks) {
        var length = min(block.downloadedBytes, 4096);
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

  void _initFreshBlocks() {
    if (_fileSize > 1024 * 1024 * 1024) {
      _kChunkSize = 64 * 1024 * 1024;
    } else if (_fileSize > 512 * 1024 * 1024) {
      _kChunkSize = 32 * 1024 * 1024;
    }
    _blocks = [];
    for (var i = 0; i < _fileSize; i += _kChunkSize) {
      var end = min(i + _kChunkSize, _fileSize);
      _blocks.add(_DownloadBlock(i, end, 0, false));
    }
    _currentBytes = 0;
  }

  /// Prepare target file for ranged downloads; recovers automatically if the
  /// existing status file is missing or corrupted.
  Future<void> _prepareRangedFile() async {
    final file = File(savePath);
    if (await _partFile.exists()) {
      try {
        await _partFile.delete();
      } catch (_) {}
    }

    if (await file.exists() &&
        file.lengthSync() == _fileSize &&
        await _tryReadStatus()) {
      _file = await file.open(mode: FileMode.append);
      await _dropMissingData();
      _currentBytes = _blocks.fold<int>(
        0,
        (previousValue, element) => previousValue + element.downloadedBytes,
      );
      return;
    }

    await _deleteStatusFiles();
    if (await file.exists()) {
      await file.delete();
    }
    await file.create(recursive: true);
    _file = await file.open(mode: FileMode.append);
    await _file!.truncate(_fileSize);
    _initFreshBlocks();
  }

  Future<void> _probeSize() async {
    int? parsed;
    try {
      final res = await _dio.head(url, cancelToken: _cancelToken);
      final length = res.headers["content-length"]?.first;
      if (length != null) {
        final value = int.tryParse(length.trim());
        if (value != null && value > 0) {
          parsed = value;
        }
      }
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status != 405 && status != 501) {
        rethrow;
      }
    }
    if (parsed == null) {
      _unknownSize = true;
      _fileSize = 0;
    } else {
      _unknownSize = false;
      _fileSize = parsed;
    }
  }

  Stream<DownloadingStatus> start() {
    setProxy(proxy);
    var stream = StreamController<DownloadingStatus>();
    _download(stream);
    return stream.stream;
  }

  int _reportedTotal() {
    if (!_unknownSize) return _fileSize;
    final expected = _expectedStreamLength;
    if (expected != null && expected > _currentBytes) return expected;
    return _currentBytes + 1;
  }

  void _reportStatus(StreamController<DownloadingStatus> stream) {
    if (!stream.isClosed) {
      stream.add(DownloadingStatus(_currentBytes, _reportedTotal(), 0));
    }
  }

  void _startProgressTimer(StreamController<DownloadingStatus> resultStream) {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_canceled ||
          resultStream.isClosed ||
          (!_unknownSize && _currentBytes >= _fileSize)) {
        timer.cancel();
        return;
      }
      resultStream.add(DownloadingStatus(
        _currentBytes,
        _reportedTotal(),
        _currentBytes - _lastBytes,
      ));
      _lastBytes = _currentBytes;
    });
  }

  void _download(StreamController<DownloadingStatus> resultStream) async {
    try {
      await _probeSize();
      if (_canceled) return;

      if (_unknownSize) {
        await _downloadUnknownSize(resultStream);
        return;
      }

      await _prepareRangedFile();
      if (_canceled) return;

      // Check if file is already downloaded
      if (_currentBytes >= _fileSize) {
        await _closeFile();
        await _deleteStatusFiles();
        if (!resultStream.isClosed) {
          resultStream.add(DownloadingStatus(_currentBytes, _fileSize, 0, true));
        }
        return;
      }

      _reportStatus(resultStream);
      _startProgressTimer(resultStream);

      await _scheduleDownload();
      await _writeChain;
      await _closeFile();
      if (_canceled) return;

      if (_currentBytes < _fileSize) {
        throw Exception("Download failed: Expected $_fileSize bytes, "
            "but only $_currentBytes bytes downloaded.");
      }

      await _deleteStatusFiles();
      if (!resultStream.isClosed) {
        resultStream.add(DownloadingStatus(_currentBytes, _fileSize, 0, true));
      }
    } catch (e, s) {
      await _writeChain;
      await _closeFile();
      if (!_canceled && !resultStream.isClosed) {
        resultStream.addError(e, s);
      }
    } finally {
      _timer?.cancel();
      _timer = null;
      await _writeChain;
      await _closeFile();
      if (!resultStream.isClosed) {
        await resultStream.close();
      }
    }
  }

  Future<void> _downloadUnknownSize(
      StreamController<DownloadingStatus> resultStream) async {
    await _deleteStatusFiles();
    _currentBytes = 0;
    _lastBytes = 0;
    _expectedStreamLength = null;

    await _partFile.parent.create(recursive: true);
    if (await _partFile.exists()) {
      await _partFile.delete();
    }
    _file = await _partFile.open(mode: FileMode.write);
    var completed = false;
    try {
      final res = await _dio.get<ResponseBody>(
        url,
        cancelToken: _cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          headers: const {
            "Accept": "*/*",
            "Accept-Encoding": "identity",
          },
          preserveHeaderCase: true,
        ),
      );
      if (_canceled) return;
      if (res.data == null) {
        throw Exception("Download failed: empty response body");
      }
      final headerLen = res.headers["content-length"]?.first;
      if (headerLen != null) {
        final parsed = int.tryParse(headerLen.trim());
        if (parsed != null && parsed > 0) {
          _expectedStreamLength = parsed;
        }
      }

      _reportStatus(resultStream);
      _startProgressTimer(resultStream);

      final buffer = <int>[];
      await for (final chunk in res.data!.stream) {
        if (_canceled) return;
        buffer.addAll(chunk);
        if (buffer.length >= 16 * 1024) {
          await _file!.writeFrom(buffer);
          _currentBytes += buffer.length;
          buffer.clear();
        }
      }
      if (_canceled) return;
      if (buffer.isNotEmpty) {
        await _file!.writeFrom(buffer);
        _currentBytes += buffer.length;
        buffer.clear();
      }

      if (_currentBytes <= 0) {
        throw Exception("Download failed: server returned 0 bytes");
      }
      if (_expectedStreamLength != null &&
          _currentBytes != _expectedStreamLength) {
        throw Exception(
            "Download failed: Expected $_expectedStreamLength bytes, "
            "but only $_currentBytes bytes downloaded.");
      }

      await _file!.flush();
      await _closeFile();

      final target = File(savePath);
      if (await target.exists()) {
        await target.delete();
      }
      await _partFile.rename(savePath);
      completed = true;
      _fileSize = _currentBytes;
      _unknownSize = false;
      if (!resultStream.isClosed) {
        resultStream.add(DownloadingStatus(_currentBytes, _fileSize, 0, true));
      }
    } finally {
      await _closeFile();
      if (!completed && await _partFile.exists()) {
        try {
          await _partFile.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _closeFile() async {
    final file = _file;
    _file = null;
    if (file != null) {
      try {
        await file.close();
      } catch (_) {}
    }
  }

  Future<void> _flushBlockBuffer(_DownloadBlock block, List<int> data) {
    if (data.isEmpty) return Future.value();
    final bytes = List<int>.from(data);
    final op = _writeChain.then((_) async {
      if (_canceled || _file == null) return;
      await _file!.setPosition(block.start + block.downloadedBytes);
      await _file!.writeFrom(bytes);
      block.downloadedBytes += bytes.length;
      _currentBytes += bytes.length;
      await _writeStatus();
    });
    _writeChain = op.catchError((_) {});
    return op;
  }

  Future<void> _scheduleDownload() async {
    final active = <Future<void>>{};
    Object? firstError;
    StackTrace? firstStack;

    Future<void> runBlock(_DownloadBlock block) async {
      try {
        await _fetchBlock(block);
      } catch (e, s) {
        if (firstError == null) {
          firstError = e;
          firstStack = s;
          if (!_cancelToken.isCancelled) {
            _cancelToken.cancel("block download failed");
          }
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
      final block = _blocks.firstWhereOrNull((element) =>
          !element.downloading &&
          element.end - element.start > element.downloadedBytes);
      if (block == null) {
        break;
      }
      block.downloading = true;
      late final Future<void> task;
      task = runBlock(block).whenComplete(() => active.remove(task));
      active.add(task);
    }

    if (active.isNotEmpty) {
      await Future.wait(active);
    }
    if (firstError != null && !_canceled) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }
  }

  Future<void> _fetchBlock(_DownloadBlock block) async {
    final start = block.start;
    final end = block.end;

    if (start >= _fileSize) {
      return;
    }

    final rangeStart = start + block.downloadedBytes;
    final expectedRemaining = end - rangeStart;
    if (expectedRemaining <= 0) {
      return;
    }

    var options = Options(
      responseType: ResponseType.stream,
      headers: {
        "Range": "bytes=$rangeStart-${end - 1}",
        "Accept": "*/*",
        "Accept-Encoding": "deflate, gzip",
      },
      preserveHeaderCase: true,
    );
    var res = await _dio.get<ResponseBody>(
      url,
      options: options,
      cancelToken: _cancelToken,
    );
    if (_canceled) return;
    if (res.data == null) {
      throw Exception("Failed to block $start-$end");
    }

    var buffer = <int>[];
    await for (var data in res.data!.stream) {
      if (_canceled) return;
      buffer.addAll(data);
      if (buffer.length >= 16 * 1024) {
        final chunk = buffer;
        buffer = <int>[];
        await _flushBlockBuffer(block, chunk);
      }
    }

    if (!_canceled && buffer.isNotEmpty) {
      await _flushBlockBuffer(block, buffer);
    }

    if (!_canceled && block.downloadedBytes < end - start) {
      throw Exception(
          "Incomplete block $start-$end: got ${block.downloadedBytes}/${end - start} bytes");
    }
  }

  Future<void> stop() async {
    _canceled = true;
    _timer?.cancel();
    _timer = null;
    if (!_cancelToken.isCancelled) {
      _cancelToken.cancel("stopped");
    }
    await _writeChain;
    await _closeFile();
  }
}

class DownloadingStatus {
  /// The current downloaded bytes
  final int downloadedBytes;

  /// The total bytes of the file
  final int totalBytes;

  /// Whether the download is finished
  final bool isFinished;

  /// The download speed in bytes per second
  final int bytesPerSecond;

  const DownloadingStatus(
      this.downloadedBytes, this.totalBytes, this.bytesPerSecond,
      [this.isFinished = false]);

  @override
  String toString() {
    return "Downloaded: $downloadedBytes/$totalBytes ${isFinished ? "Finished" : ""}";
  }
}

class _DownloadBlock {
  final int start;
  final int end;
  int downloadedBytes;
  bool downloading;

  _DownloadBlock(this.start, this.end, this.downloadedBytes, this.downloading);

  @override
  String toString() {
    return "$start-$end-$downloadedBytes";
  }

  factory _DownloadBlock.fromString(String str) {
    final parts = str.split("-");
    if (parts.length != 3) {
      throw FormatException("Invalid download block: $str");
    }
    return _DownloadBlock(
      int.parse(parts[0]),
      int.parse(parts[1]),
      int.parse(parts[2]),
      false,
    );
  }
}
