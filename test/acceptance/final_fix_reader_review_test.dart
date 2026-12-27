import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/hitomi/hitomi_comic_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';

/// Online + local capable [PicacgReadingData] that uses the real
/// [ReadingData.createImageProvider] and [ReadingData.loadImage] paths.
class _ReviewReadingData extends PicacgReadingData {
  _ReviewReadingData(
    String id,
    this.onlineLengths, {
    this.epGate,
  }) : super(
          'Review $id',
          id,
          [for (int i = 1; i <= onlineLengths.length; i++) '第$i话'],
        );

  final List<int> onlineLengths;
  Completer<void>? epGate;

  final epRequests = <int>[];
  final imageUrlRequests = <String>[];
  final providerTypes = <String>[];
  int downloadedChecks = 0;

  @override
  bool get downloaded {
    downloadedChecks++;
    return super.downloaded;
  }

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) async {
    epRequests.add(ep);
    if (epGate != null) {
      await epGate!.future;
    }
    return Res([
      for (int i = 1; i <= onlineLengths[ep - 1]; i++) 'https://fake/$id/$ep/$i',
    ]);
  }

  @override
  ImageProvider createImageProvider(int ep, int page, String url) {
    final provider = super.createImageProvider(ep, page, url);
    providerTypes.add(provider.runtimeType.toString());
    return provider;
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) async* {
    imageUrlRequests.add(url);
    if (url.isEmpty) {
      throw 'empty-url-error';
    }
    yield DownloadProgress(1, 1, url, '', kTinyPngBytes);
  }
}

class _NoChapterReadingData extends _ReviewReadingData {
  _NoChapterReadingData(String id, int length) : super(id, [length]);

  @override
  bool get hasEp => false;
}

void _writeDownloadedComic(
  String id, {
  required List<int> lengths,
  required List<int> downloadedEps,
  bool notify = true,
  bool hasEp = true,
}) {
  final dm = DownloadManager();
  final dirName = id;
  final baseDir = Directory('${dm.path}/$dirName')..createSync(recursive: true);
  for (final epZero in downloadedEps) {
    final epNum = epZero + 1;
    final epDir = Directory(hasEp ? '${baseDir.path}/$epNum' : baseDir.path)
      ..createSync(recursive: true);
    for (int p = 0; p < lengths[epZero]; p++) {
      File('${epDir.path}/$p.png').writeAsBytesSync(kTinyPngBytes);
    }
  }
  final comicJson = {
    'comicItem': {
      'creator': {
        'id': 'c1',
        'title': 't',
        'email': 'e',
        'name': 'n',
        'level': 1,
        'exp': 0,
        'avatarUrl': '',
        'frameUrl': null,
        'isPunched': false,
        'slogan': null,
      },
      'id': id,
      'title': 'Downloaded $id',
      'description': '',
      'thumbUrl': '',
      'author': 'author',
      'chineseTeam': '',
      'categories': <String>[],
      'tags': <String>[],
      'likes': 0,
      'comments': 0,
      'isLiked': false,
      'isFavourite': false,
      'epsCount': lengths.length,
      'time': '2026-01-01',
      'pagesCount': lengths.fold<int>(0, (a, b) => a + b),
    },
    'chapters': [for (int i = 1; i <= lengths.length; i++) '第$i话'],
    'size': 1.0,
    'downloadedChapters': downloadedEps,
  };
  final db = sqlite3.open('${dm.path}/download.db');
  try {
    db.execute('''
      insert or replace into download
      values (?,?,?,?,?,?,?)
    ''', [
      id,
      'Downloaded $id',
      'author',
      DateTime.now().millisecondsSinceEpoch,
      dirName,
      1.0,
      jsonEncode(comicJson),
    ]);
  } finally {
    db.dispose();
  }
  if (notify) {
    dm.libraryChanged();
  }
}

void _addHistory(
  ReadingData d, {
  int ep = 1,
  int page = 1,
  Set<int> read = const {1},
  int? maxPage,
}) {
  HistoryManager().addHistory(
    History(
      const HistoryType(99),
      DateTime.now(),
      d.title,
      '',
      '',
      ep,
      page,
      d.id,
      Set<int>.from(read),
      maxPage,
    ),
  );
}

Future<void> _pumpAsyncDecode(WidgetTester tester, ReaderTestHarness h) async {
  await h.settle(tester, steps: 2);
  await h.waitUntil(
    tester,
    () =>
        !h.logic().isLoading &&
        find.byType(CircularProgressIndicator).evaluate().isEmpty &&
        h.logic().shownImages.isNotEmpty,
  );
  await h.settle(tester, steps: 2);
}

HitomiComic _syntheticHitomiComic(String id) => HitomiComic(
      id,
      'Synthetic Hitomi $id',
      [],
      'fake',
      null,
      'cn',
      null,
      null,
      [],
      '',
      List.generate(
        7,
        (i) => HitomiFile('p$i', 'fake$i', false, false, 14, 10, id),
      ),
      [],
      '',
    );

void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(h.resetSettings);
  tearDownAll(h.tearDownAll);

  // =========================================================================
  // Focus 1: Currently displayed chapter finishing download (all 6 modes)
  // =========================================================================
  group('Focus 1: currently viewed chapter finishing download', () {
    testWidgets(
        'control: unrelated chapter finishing download does not flash displayed page across all 6 modes',
        (tester) async {
      for (final mode in ['1', '2', '3', '4', '5', '6']) {
        appdata.settings[9] = mode;
        appdata.settings[90] = '0';
        final id = 'rev_f1_ctrl_$mode';
        final d = _ReviewReadingData(id, [4, 4])
          ..historyModel = FakeHistoryModel(id);
        _addHistory(d, ep: 1, page: 2, read: {1}, maxPage: 4);

        await h.open(tester, d, ep: 1, page: 2);
        await _pumpAsyncDecode(tester, h);

        expect(find.byType(CircularProgressIndicator), findsNothing,
            reason: 'mode $mode: baseline image should be loaded');
        expect(
          h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
          contains((1, 2)),
          reason: 'mode $mode: baseline page 2 should be shown',
        );

        // Chapter 2 (not currently viewed) finishes downloading
        _writeDownloadedComic(id, lengths: [4, 4], downloadedEps: [1]);
        await tester.pump();
        await tester.pump();

        expect(find.byType(CircularProgressIndicator), findsNothing,
            reason: 'mode $mode: unrelated chapter download must not flash');
        expect(
          h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
          contains((1, 2)),
          reason: 'mode $mode: shownImages must stay intact',
        );

        await h.close(tester);
      }
    });

    for (final mode in ['1', '2', '3', '4', '5', '6']) {
      testWidgets(
          'bug1 (mode $mode): currently viewed chapter finishing download must not flash spinner or drop shownImages',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.settings[90] = '0';
        final id = 'rev_f1_flash_$mode';
        final d = _ReviewReadingData(id, [4, 4])
          ..historyModel = FakeHistoryModel(id);
        _addHistory(d, ep: 1, page: 2, read: {1}, maxPage: 4);

        await h.open(tester, d, ep: 1, page: 2);
        await _pumpAsyncDecode(tester, h);

        expect(find.byType(CircularProgressIndicator), findsNothing,
            reason: 'mode $mode: page 2 should already be displayed');
        expect(
          h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
          contains((1, 2)),
          reason: 'mode $mode: page 2 should be in shownImages before download completes',
        );

        // Currently viewed chapter 1 finishes downloading
        _writeDownloadedComic(id, lengths: [4, 4], downloadedEps: [0]);
        // Pump immediate rebuild frames (before async FileImageProvider disk decode completes)
        await tester.pump();
        await tester.pump();

        final spinnerDuringSwitch =
            find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
        final shownDuringSwitch = h
            .logic()
            .shownImages
            .map((e) => (e.$1.order, e.$2 + 1))
            .toList();

        // Let decode finish cleanly before closing
        await _pumpAsyncDecode(tester, h);
        await h.close(tester);

        expect(
          spinnerDuringSwitch,
          isFalse,
          reason:
              'mode $mode: already-displayed page flashed CircularProgressIndicator when chapter 1 finished downloading',
        );
        expect(
          shownDuringSwitch,
          contains((1, 2)),
          reason:
              'mode $mode: already-displayed page dropped out of shownImages during switch to local file',
        );
      });
    }

    testWidgets(
        'bug1b (mode 1): zoomed page must not corrupt initialScale when current chapter finishes downloading',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';
      const id = 'rev_f1_zoom_1';
      final d = _ReviewReadingData(id, [4, 4])
        ..historyModel = FakeHistoryModel(id);
      _addHistory(d, ep: 1, page: 2, read: {1}, maxPage: 4);

      await h.open(tester, d, ep: 1, page: 2);
      await _pumpAsyncDecode(tester, h);

      final ctrl = h.logic().photoViewController!;
      final originalInitialScale = ctrl.getInitialScale?.call();
      expect(originalInitialScale, isNotNull);

      // User zooms in to 2.5x
      ctrl.scale = originalInitialScale! * 2.5;
      await tester.pump();
      expect(ctrl.scale, closeTo(originalInitialScale * 2.5, 0.01));

      // Chapter 1 finishes downloading while user is zoomed in
      _writeDownloadedComic(id, lengths: [4, 4], downloadedEps: [0]);
      await _pumpAsyncDecode(tester, h);

      final afterInitialScale = ctrl.getInitialScale?.call();
      final afterScale = ctrl.scale;
      await h.close(tester);

      expect(
        afterScale,
        closeTo(originalInitialScale * 2.5, 0.01),
        reason: 'zoom scale should stay preserved',
      );
      expect(
        afterInitialScale,
        closeTo(originalInitialScale, 0.01),
        reason:
            'PhotoViewCore remount overwrote initialScale with zoomed scale ($afterInitialScale vs $originalInitialScale)',
      );
    });
  });

  // =========================================================================
  // Focus 2: Too frequent notifications / DB query storm in merged series
  // =========================================================================
  group('Focus 2: frequent download notifications during reading', () {
    testWidgets(
        'control: opening a newly downloaded chapter refreshes downloadedEps and loads locally',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';
      const id = 'rev_f2_ctrl';
      final d = _ReviewReadingData(id, [3, 3])
        ..historyModel = FakeHistoryModel(id);
      _addHistory(d, ep: 1, page: 1, read: {1}, maxPage: 3);

      await h.open(tester, d, ep: 1, page: 1);
      await _pumpAsyncDecode(tester, h);

      _writeDownloadedComic(id, lengths: [3, 3], downloadedEps: [1]);
      d.epRequests.clear();
      d.imageUrlRequests.clear();
      h.logic().jumpToChapter(2);
      await _pumpAsyncDecode(tester, h);

      expect(d.downloadedEps, [1]);
      expect(d.epRequests, isEmpty);
      expect(d.imageUrlRequests, isEmpty);
      await h.close(tester);
    });

    testWidgets(
        'bug2: progress-only download notifications while reading 30-book merged series must not re-query DB on every tick',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';

      final books = <_ReviewReadingData>[];
      final seriesChapters = <SeriesChapter>[];
      for (int i = 0; i < 30; i++) {
        final id = 'rev_f2_series_book_$i';
        _writeDownloadedComic(id, lengths: [2], downloadedEps: [0], notify: false);
        final book = _ReviewReadingData(id, [2])
          ..historyModel = FakeHistoryModel(id);
        _addHistory(book, ep: 1, page: 1, read: {1}, maxPage: 2);
        books.add(book);
        seriesChapters.add(SeriesChapter(book, 1, 'Book $i'));
      }

      final series = SeriesReadingData('Big Series', seriesChapters);
      await h.open(tester, series, ep: 1, page: 1);
      await _pumpAsyncDecode(tester, h);

      for (final b in books) {
        b.downloadedChecks = 0;
      }

      // Simulate 100 unrelated download progress/speed ticks (DownloadManager.notifyListeners
      // fires 2x per image + 1x per second without any change to download.db)
      for (int tick = 0; tick < 100; tick++) {
        DownloadManager().notifyListeners();
      }
      await h.settle(tester);

      final totalChecks =
          books.fold<int>(0, (sum, b) => sum + b.downloadedChecks);
      await h.close(tester);

      expect(
        totalChecks,
        0,
        reason:
            '100 progress-only notifications caused $totalChecks DB checks on UI thread with zero library changes',
      );
    });
  });

  // =========================================================================
  // Focus 3: Touching downloads while reading
  // =========================================================================
  group('Focus 3: mutating downloads while reading', () {
    testWidgets(
        'control: updatePath(transform: true) keeps open downloaded comic readable without error',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';
      const id = 'rev_f3_ctrl_move';
      _writeDownloadedComic(id, lengths: [3], downloadedEps: [0]);
      final d = _ReviewReadingData(id, [3])
        ..historyModel = FakeHistoryModel(id);
      _addHistory(d, ep: 1, page: 2, read: {1}, maxPage: 3);

      await h.open(tester, d, ep: 1, page: 2);
      await _pumpAsyncDecode(tester, h);
      expect(
        h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
        contains((1, 2)),
      );

      final oldPath = DownloadManager().path!;
      final tempDest = Directory.systemTemp.createTempSync('pica-move-ctrl-');
      addTearDown(() async {
        await DownloadManager().updatePath(oldPath, transform: true);
        if (tempDest.existsSync()) tempDest.deleteSync(recursive: true);
      });

      final res = await tester.runAsync(
        () => DownloadManager().updatePath(tempDest.path, transform: true),
      );
      await h.settle(tester);

      expect(res, 'ok');
      expect(tester.takeException(), isNull);
      expect(
        h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
        contains((1, 2)),
      );
      await h.close(tester);
    });

    testWidgets(
        'bug3a: updatePath(transform: false) to empty dir while reader is open must not crash with null _db',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';
      const id = 'rev_f3_null_db';
      final d = _ReviewReadingData(id, [3])
        ..historyModel = FakeHistoryModel(id);
      _addHistory(d, ep: 1, page: 2, read: {1}, maxPage: 3);

      await h.open(tester, d, ep: 1, page: 2);
      await _pumpAsyncDecode(tester, h);

      final oldPath = DownloadManager().path!;
      final emptyDest = Directory.systemTemp.createTempSync('pica-empty-dir-');
      addTearDown(() async {
        await DownloadManager().updatePath(oldPath, transform: false);
        if (emptyDest.existsSync()) emptyDest.deleteSync(recursive: true);
      });

      final zoneErrors = <Object>[];
      final res = await tester.runAsync(() async {
        return await runZonedGuarded(
          () => DownloadManager().updatePath(emptyDest.path, transform: false),
          (error, stack) => zoneErrors.add(error),
        );
      });
      await h.settle(tester);

      final widgetErr = tester.takeException();
      await h.close(tester, allowImageError: true);

      expect(res, 'ok');
      expect(
        [...zoneErrors, if (widgetErr != null) widgetErr],
        isEmpty,
        reason:
            'updatePath(transform: false) called _getInfo -> _saveInfo -> notifyListeners while _db was null, crashing _onDownloadsChanged',
      );
    });

    testWidgets(
        'bug3b: removing currently read downloaded comic must not swap displayed page into broken empty-URL network request',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';
      const id = 'rev_f3_del_current';
      _writeDownloadedComic(id, lengths: [3], downloadedEps: [0]);
      final d = _ReviewReadingData(id, [3])
        ..historyModel = FakeHistoryModel(id);
      _addHistory(d, ep: 1, page: 2, read: {1}, maxPage: 3);

      await h.open(tester, d, ep: 1, page: 2);
      await _pumpAsyncDecode(tester, h);

      expect(
        h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
        contains((1, 2)),
      );
      expect(d.imageUrlRequests, isEmpty);

      // Delete the downloaded comic and trigger library notification
      // (as happens on replaceLibrary / updatePath / background download tick)
      await tester.runAsync(() => DownloadManager().delete([id]));
      DownloadManager().libraryChanged();
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 5));
      }
      await h.settle(tester);

      final emptyUrlRequests =
          d.imageUrlRequests.where((u) => u.isEmpty).toList();
      final emptyErrVisible =
          find.textContaining('empty-url-error').evaluate().isNotEmpty;

      await h.close(tester, allowImageError: true);

      expect(
        emptyUrlRequests,
        isEmpty,
        reason:
            'removing local comic switched chapter with empty URLs ["","",""] to StreamImageProvider("") instead of preserving or reloading network URLs',
      );
      expect(
        emptyErrVisible,
        isFalse,
        reason: 'displayed page turned into empty-URL network error',
      );
    });

    testWidgets(
        'bug3c: deleting another downloaded chapter via deleteEpisode while reading must fall back to network when opened',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';
      const id = 'rev_f3_del_ep';
      _writeDownloadedComic(id, lengths: [3, 3], downloadedEps: [0, 1]);
      final d = _ReviewReadingData(id, [3, 3])
        ..historyModel = FakeHistoryModel(id);
      _addHistory(d, ep: 1, page: 1, read: {1}, maxPage: 3);

      await h.open(tester, d, ep: 1, page: 1);
      await _pumpAsyncDecode(tester, h);
      expect(d.downloadedEps, [0, 1]);

      // Delete chapter 2 (0-based ep=1) while user is reading chapter 1
      final downloadedItem =
          await tester.runAsync(() => DownloadManager().getComicOrNull(id));
      expect(downloadedItem, isNotNull);
      final delErr = await tester.runAsync(
        () => DownloadManager().deleteEpisode(downloadedItem!, 1),
      );
      expect(delErr, isNull);

      // User jumps to chapter 2: must load from network instead of throwing PathNotFoundException
      h.logic().jumpToChapter(2);
      await _pumpAsyncDecode(tester, h);

      final urlsLoaded = h.logic().urls.isNotEmpty;
      final errorMsg = h.logic().errorMessage;
      final ep2NetworkCalled = d.epRequests.contains(2);
      await h.close(tester, allowImageError: true);

      expect(
        urlsLoaded,
        isTrue,
        reason:
            'chapter 2 failed to load after deleteEpisode (errorMessage=$errorMsg) because deleteEpisode did not notify and loadEp skipped refreshDownloaded',
      );
      expect(ep2NetworkCalled, isTrue);
    });
  });

  // =========================================================================
  // Focus 4: Page count mismatch between downloaded and online versions
  // =========================================================================
  group('Focus 4: downloaded vs online page count mismatch', () {
    testWidgets(
        'control: same page count online and downloaded finishes last chapter cleanly',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '1';
      const id = 'rev_f4_ctrl_same';
      final d = _ReviewReadingData(id, [3, 4])
        ..historyModel = FakeHistoryModel(id);
      _addHistory(d, ep: 1, page: 2, read: {1}, maxPage: 3);

      await h.open(tester, d, ep: 1, page: 2);
      await _pumpAsyncDecode(tester, h);
      expect(h.logic().chapters[2]?.urls.length, 4);

      _writeDownloadedComic(id, lengths: [3, 4], downloadedEps: [1]);
      await h.settle(tester);

      h.logic().jumpToChapter(2);
      await _pumpAsyncDecode(tester, h);
      h.logic().jumpToPage(4);
      await _pumpAsyncDecode(tester, h);

      expect(
        h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
        contains((2, 4)),
      );
      await h.close(tester);
      final snap = h.readDb(id)!;
      expect((snap.ep, snap.page, snap.maxPage), (0, 0, 4));
      expect(snap.readEpisode, {1, 2});
    });

    for (final (shape, local, expected) in [
      ('chapters', 6, (2, 4)),
      ('chapters', 3, (0, 0)),
      ('series', 6, (1, 4)),
      ('series', 4, (0, 0)),
      ('series without chapters', 6, (1, 4)),
      ('series without chapters', 4, (0, 0)),
    ]) {
      testWidgets(
          'last of $shape with 4 pages online and $local downloaded since '
          'ends at $expected', (tester) async {
        appdata.settings[9] = '1';
        appdata.settings[90] = '1';
        final id = 'rev_f4_${shape.replaceAll(' ', '_')}_$local';
        final hasEp = !shape.contains('without');
        _ReviewReadingData book(String id, int length) =>
            (hasEp
                ? _ReviewReadingData(id, [length])
                : _NoChapterReadingData(id, length))
              ..historyModel = FakeHistoryModel(id);
        final ReadingData data;
        if (shape == 'chapters') {
          data = _ReviewReadingData(id, [3, 4])
            ..historyModel = FakeHistoryModel(id);
          _addHistory(data, ep: 1, page: 2, read: {1}, maxPage: 3);
        } else {
          final first = book('${id}_first', 3), last = book(id, 4);
          _addHistory(first, ep: 1, page: 2, read: {1}, maxPage: 3);
          _addHistory(last, ep: 0, page: 0, read: {});
          data = SeriesReadingData('Series $id', [
            SeriesChapter(first, 1, 'First'),
            SeriesChapter(last, 1, 'Last'),
          ]);
        }

        await h.open(tester, data, ep: 1, page: 2);
        await _pumpAsyncDecode(tester, h);
        expect(h.logic().chapters[2]?.urls.length, 4);
        if (shape == 'chapters') {
          _writeDownloadedComic(id, lengths: [3, local], downloadedEps: [1]);
        } else {
          _writeDownloadedComic(id,
              lengths: [local], downloadedEps: [0], hasEp: hasEp);
        }
        await h.settle(tester);
        h.logic().jumpToChapter(2);
        await _pumpAsyncDecode(tester, h);
        h.logic().jumpToPage(4);
        await _pumpAsyncDecode(tester, h);
        expect(h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
            contains((2, 4)));
        await h.close(tester);
        final saved = h.readDb(id)!;
        expect((saved.ep, saved.page), expected);
        // Pages that were never shown are not read.
        expect(HistoryManager().findSync(id)!.finished, expected == (0, 0));
      });
    }

    for (final (local, finished) in [(6, false), (4, true)]) {
      testWidgets(
          'an old record at 4 / 4 with $local pages downloaded is '
          '${finished ? '' : 'not '}finished', (tester) async {
        final id = 'rev_f4_old_$local';
        final data = _ReviewReadingData(id, [3, 4])
          ..historyModel = FakeHistoryModel(id);
        _writeDownloadedComic(id, lengths: [3, local], downloadedEps: [1]);
        _addHistory(data, ep: 2, page: 4, read: {1, 2}, maxPage: 4);
        expect(HistoryManager().findSync(id)!.finished, isNull);
        expect(data.history!.finished, finished);
        expect(data.start, finished ? (1, 0) : (2, 4));
      });
    }

    testWidgets(
        'bug4a: downloaded chapter with fewer pages than online breaks viewed/trailing pages and chapter-end finish',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';
      const id = 'rev_f4_fewer';
      // Online has 5 pages in chapter 1; user is already viewing page 4 online
      final d = _ReviewReadingData(id, [5])
        ..historyModel = FakeHistoryModel(id);
      _addHistory(d, ep: 1, page: 4, read: {1}, maxPage: 5);

      await h.open(tester, d, ep: 1, page: 4);
      await _pumpAsyncDecode(tester, h);
      expect(
        h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
        contains((1, 4)),
      );

      // Chapter 1 finishes downloading, but local version has only 3 pages (0..2)
      _writeDownloadedComic(id, lengths: [3], downloadedEps: [0]);
      await _pumpAsyncDecode(tester, h);

      final fileNotFoundOnPage4 =
          find.textContaining('File not found').evaluate().isNotEmpty;

      // Also check reaching last page & marking comic finished
      h.logic().jumpToPage(h.logic().length);
      await _pumpAsyncDecode(tester, h);
      final fileNotFoundOnLast =
          find.textContaining('File not found').evaluate().isNotEmpty;
      final lastPageShown = h.logic().shownImages.isNotEmpty;

      await h.close(tester, allowImageError: true);
      final snap = h.readDb(id)!;

      expect(
        fileNotFoundOnPage4,
        isFalse,
        reason:
            'already-displayed online page 4 turned into "File not found" when 3-page local download finished',
      );
      expect(
        fileNotFoundOnLast,
        isFalse,
        reason: 'last page broke with "File not found" because urls.length stayed 5',
      );
      expect(lastPageShown, isTrue);
      expect(
        (snap.ep, snap.page),
        (0, 0),
        reason: 'reaching end of last chapter must still mark comic finished (0, 0)',
      );
    });
  });

  // =========================================================================
  // Focus 5: Listener cleanup verification
  // =========================================================================
  group('Focus 5: DownloadManager listener cleanup', () {
    testWidgets(
        'verify5: repeated open/close, merged series, and mid-load exit leave zero leaked listeners',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';

      final closedData = <_ReviewReadingData>[];

      // 1. Repeated open & close (5 times)
      for (int i = 0; i < 5; i++) {
        final id = 'rev_f5_repeat_$i';
        final d = _ReviewReadingData(id, [2])
          ..historyModel = FakeHistoryModel(id);
        _addHistory(d, ep: 1, page: 1, read: {1}, maxPage: 2);
        await h.open(tester, d, ep: 1, page: 1);
        await _pumpAsyncDecode(tester, h);
        await h.close(tester);
        d.downloadedChecks = 0;
        closedData.add(d);
      }

      // 2. Merged series open & close
      final sBook1 = _ReviewReadingData('rev_f5_sb1', [2])
        ..historyModel = FakeHistoryModel('rev_f5_sb1');
      final sBook2 = _ReviewReadingData('rev_f5_sb2', [2])
        ..historyModel = FakeHistoryModel('rev_f5_sb2');
      _writeDownloadedComic('rev_f5_sb1',
          lengths: [2], downloadedEps: [0], notify: false);
      _writeDownloadedComic('rev_f5_sb2',
          lengths: [2], downloadedEps: [0], notify: false);
      _addHistory(sBook1, ep: 1, page: 1, read: {1}, maxPage: 2);
      _addHistory(sBook2, ep: 1, page: 1, read: {1}, maxPage: 2);
      final series = SeriesReadingData('Clean Series', [
        SeriesChapter(sBook1, 1, 'B1'),
        SeriesChapter(sBook2, 1, 'B2'),
      ]);
      await h.open(tester, series, ep: 1, page: 1);
      await _pumpAsyncDecode(tester, h);
      await h.close(tester);
      sBook1.downloadedChecks = 0;
      sBook2.downloadedChecks = 0;
      closedData.addAll([sBook1, sBook2]);

      // 3. Exit mid-load (loadEpNetwork still blocked)
      final gate = Completer<void>();
      final mid = _ReviewReadingData('rev_f5_midload', [2], epGate: gate)
        ..historyModel = FakeHistoryModel('rev_f5_midload');
      _addHistory(mid, ep: 0, page: 0, read: {});
      await h.open(tester, mid, ep: 1, page: 1);
      expect(h.logic().isLoading, isTrue);
      await h.close(tester);
      gate.complete();
      await tester.pump();
      mid.downloadedChecks = 0;
      closedData.add(mid);

      // Fire notifications after everything is closed
      for (int i = 0; i < 5; i++) {
        DownloadManager().notifyListeners();
      }
      await tester.pump();

      for (final d in closedData) {
        expect(
          d.downloadedChecks,
          0,
          reason: 'leaked listener accessed closed ${d.id}',
        );
      }
    });
  });

  // =========================================================================
  // Focus 6: Hitomi thumbnail click verification
  // =========================================================================
  group('Focus 6: Hitomi thumbnail tap history & resume verification', () {
    testWidgets(
        'verify6: existing history preserved on tap+fail; first-open fail resumes page 1; shown target saves page 5',
        (tester) async {
      appdata.settings[9] = '1';

      // Case A: Existing history (1, 3) -> tap thumbnail 5 (index 4) -> must NOT overwrite history before image shows
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const Scaffold(),
        ),
      );
      const pageExisting = HitomiComicPage.fromLink('synthetic-hitomi_rev_ex');
      final comicExisting = _syntheticHitomiComic('hitomi_rev_ex');
      HistoryManager().addHistory(
        History(
          HistoryType.hitomi,
          DateTime.now(),
          comicExisting.title,
          '',
          '',
          1,
          3,
          comicExisting.target,
          {1},
          7,
        ),
      );
      StateController.put(ComicPageLogic<HitomiComic>()..data = comicExisting,
          tag: pageExisting.tag);
      addTearDown(() =>
          StateController.remove<ComicPageLogic<HitomiComic>>(pageExisting.tag));

      pageExisting.onThumbnailTapped(4);
      await tester.idle();
      final snapExisting = h.readDb(comicExisting.target)!;
      expect((snapExisting.ep, snapExisting.page, snapExisting.maxPage),
          (1, 3, 7));
      expect(snapExisting.readEpisode, {1});
      await tester.pumpWidget(const SizedBox());

      // Case B: Existing history (1, 3), target page 5 fails in reader -> exit -> re-enter resumes page 3
      final dExisting =
          h.createComic([7], chapters: false, initialEp: 1, initialPage: 3, initialRead: {1}, initialMaxPage: 7);
      FakeImage.broken.add('${dExisting.id}/1/5');
      await h.open(tester, dExisting, ep: 1, page: 5);
      await h.close(tester, allowImageError: true);
      h.expectDb(dExisting, ep: 1, page: 3, maxPage: 7, readEpisode: {1});

      // Re-enter with saved history.page -> opens page 3
      FakeImage.broken.clear();
      final resumePageEx = h.readDb(dExisting.id)!.page;
      await h.open(tester, h.reopenData(dExisting), ep: 1, page: resumePageEx);
      expect(h.position(), (1, 3));
      await h.close(tester);

      // Case C: First open (0, 0), target page 5 fails -> exit -> re-enter resumes page 1; then page 5 succeeds -> resumes page 5
      final dFirst =
          h.createComic([7], chapters: false, initialEp: 0, initialPage: 0);
      FakeImage.broken.add('${dFirst.id}/1/5');
      await h.open(tester, dFirst, ep: 1, page: 5);
      await h.close(tester, allowImageError: true);
      h.expectDb(dFirst, ep: 0, page: 0, maxPage: null, readEpisode: const {});

      final resumePageAfterFail = h.readDb(dFirst.id)!.page;
      expect(resumePageAfterFail, 0);
      FakeImage.broken.clear();
      await h.open(tester, h.reopenData(dFirst),
          ep: 1, page: resumePageAfterFail);
      expect(h.position(), (1, 1));
      await h.close(tester);

      // Now open page 5 successfully -> saves (1, 5) and re-entering resumes page 5
      await h.open(tester, h.reopenData(dFirst), ep: 1, page: 5);
      expect(h.position(), (1, 5));
      await h.close(tester);
      h.expectDb(dFirst, ep: 1, page: 5, maxPage: 7, readEpisode: {1});

      final resumePageAfterSuccess = h.readDb(dFirst.id)!.page;
      expect(resumePageAfterSuccess, 5);
      await h.open(tester, h.reopenData(dFirst),
          ep: 1, page: resumePageAfterSuccess);
      expect(h.position(), (1, 5));
      await h.close(tester);
    });
  });
}
