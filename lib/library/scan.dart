import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'fingerprint.dart';

typedef ScanUpdate = ({
  int books,
  int pages,
  int bytes,
  String? issue,
  List<Comparison> matches
});
typedef _Job = (
  String,
  List<BookInput>,
  String?,
  Map<String, ExpectedLayout>,
  SendPort
);

Future<void> _scan(_Job job) async {
  final (root, books, cache, expected, port) = job;
  final index = Candidates();
  int count = 0, pages = 0, bytes = 0;
  void report(int current,
      {String? issue, List<Comparison> matches = const []}) {
    final ScanUpdate update = (
      books: count,
      pages: pages + current,
      bytes: bytes,
      issue: issue,
      matches: matches
    );
    port.send(update);
  }

  for (final book in books) {
    try {
      Volume? volume;
      for (volume in scanPages(
          root, book, cache == null ? null : Directory(cache),
          expected: expected[book.id], progress: (n) => report(n))) {
        // The isolate can be stopped here.
        await Future.delayed(Duration.zero);
      }
      final v = volume!;
      final matches = index.add(v).toList();
      pages += v.pages.length;
      bytes += v.bytes;
      count++;
      report(0,
          issue: v.complete ? null : '${book.title} · 缺页、损坏或格式异常',
          matches: matches);
    } catch (_) {
      count++;
      report(0, issue: '${book.title} · 无法扫描');
    }
  }
  port.send(true);
}

/// Only the isolate reads image bytes. Cancelling waits until it has finished
/// the current page. Stopped in the middle of it, the file would stay open, and
/// Windows could not move or delete the comic.
Stream<ScanUpdate> scanLibrary(
    String root, List<BookInput> books, String? cache) {
  final port = ReceivePort();
  final exited = Completer<void>();
  Isolate? worker;
  late StreamController<ScanUpdate> stream;
  bool completed = false;
  bool cancelled = false;

  Future<void> stop() {
    cancelled = true;
    if (!exited.isCompleted) worker?.kill(priority: Isolate.beforeNextEvent);
    return exited.future;
  }

  void finish() {
    port.close();
    exited.complete();
    if (!cancelled && !completed) stream.addError(StateError('扫描中断'));
    stream.close();
  }

  stream = StreamController(
      onCancel: stop,
      onListen: () async {
        port.listen((event) {
          if (event == null) {
            // Wait for actual isolate exit before releasing the subscription.
            finish();
          } else if (event == true) {
            completed = true;
          } else if (!cancelled && event is ScanUpdate) {
            stream.add(event);
          }
        });
        try {
          final expected = <String, ExpectedLayout>{
            for (final book in books)
              if (lookupExpectedLayout(root, book.id) case final layout?)
                book.id: layout,
          };
          worker = await Isolate.spawn(
              _scan, (root, books, cache, expected, port.sendPort),
              onError: port.sendPort, onExit: port.sendPort);
          if (cancelled) await stop();
        } catch (_) {
          if (!exited.isCompleted) finish();
        }
      });
  return stream.stream;
}
