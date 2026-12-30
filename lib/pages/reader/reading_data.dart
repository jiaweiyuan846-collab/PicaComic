part of pica_reader;

abstract class ReadingData {
  ReadingData();

  String get title;

  String get id;

  String get downloadId;

  ComicType get type;

  String get sourceKey;

  bool get hasEp;

  Map<String, String>? get eps;

  bool get downloaded => DownloadManager().isExists(downloadId);

  List<int> downloadedEps = [];

  String get favoriteId => id;

  FavoriteType get favoriteType;

  /// The comic and its chapter shown at [order]. Differs from this object only
  /// when several comics are read as one series.
  (ReadingData, int) resolve(int order) => (this, order);

  /// Used to create the reading history if there is none yet.
  HistoryMixin? historyModel;

  HistoryType get historyType =>
      historyModel?.historyType ?? favoriteType.historyType;

  History? _history;

  /// 章节数, 没有章节时为0. 列表为空时只有一章, 例如禁漫的单话漫画
  int? get chapterCount {
    if (!hasEp) return 0;
    final eps = this.eps;
    return eps == null ? null : max(1, eps.length);
  }

  bool isLastChapter(int ep) => !hasEp || ep == chapterCount;

  History? get history => _history ??= _findHistory();

  /// 旧记录没有[History.finished], 须在阅读位置改变之前推断
  History? _findHistory() {
    final history = HistoryManager().findSync(id, historyType);
    return history?..finished = isFinished(history);
  }

  /// [History.isFinished], unless that is only inferred from the position and
  /// the downloaded version goes on after it.
  bool isFinished(History history) =>
      history.isFinished(chapterCount) &&
      (history.finished != null ||
          history.ep == 0 ||
          !_hasLocalPagesAfter(history.ep, history.maxPage ?? 0));

  /// 接着看时从哪里打开. 看完过而且停在末尾的从头开始
  (int ep, int page) get start {
    final history = this.history;
    if (history == null) return (1, 0);
    final ep = max(1, history.ep), page = history.page;
    final maxPage = history.maxPage;
    final method = ReadingMethod.current;
    if (history.finished == true &&
        isLastChapter(ep) &&
        page > 0 &&
        maxPage != null &&
        maxPage > 0 &&
        method.galleryPageOf(page) >= method.galleryPageOf(maxPage) &&
        !_hasLocalPagesAfter(ep, maxPage)) {
      return (1, 0);
    }
    return (ep, page);
  }

  /// All comics that are read as one, see [HistoryManager.saveReadHistory].
  Set<(String, HistoryType)> get comicIds => {(id, historyType)};

  /// Creates the history when [historyModel] is known.
  History? ensureHistory() {
    if (history == null && historyModel != null) {
      HistoryManager().addHistory(
          History.fromModel(model: historyModel!, ep: 0, page: 0));
      _history = _findHistory();
    }
    return _history;
  }

  /// Chapters that were opened from local downloads in this session.
  final _localEps = <int>{};

  final _onlineEpUrls = <int, List<String>>{};
  final _onlineEpRequests = <int, Future<List<String>>>{};

  bool checkEpDownloaded(int ep) {
    return !hasEp || downloadedEps.contains(ep-1);
  }

  Future<Res<List<String>>> loadEp(int ep) async {
    _onlineEpUrls.remove(ep);
    _onlineEpRequests.remove(ep);
    var isLocal = false;
    try {
      if (downloaded) {
        downloadedEps =
            (await DownloadManager().getComicOrNull(downloadId))
                    ?.downloadedEps ??
                [];
        isLocal = checkEpDownloaded(ep);
      } else {
        downloadedEps = [];
      }
    } catch (_) {
      downloadedEps = [];
    }
    if (isLocal) {
      _localEps.add(ep);
      int length;
      if(hasEp) {
        length = await DownloadManager().getEpLength(downloadId, ep);
      } else {
        length = await DownloadManager().getComicLength(downloadId);
      }
      return Res(List.filled(length, ""));
    } else {
      _localEps.remove(ep);
      return await loadEpNetwork(ep);
    }
  }

  /// Whether [seen] is really the end of its chapter. A list of pages that was
  /// loaded online can be shorter than a version downloaded since then, the
  /// pages after it were never shown.
  bool isChapterEnd(SeenPosition seen) {
    if (!seen.isLast) return false;
    final (data, ep) = resolve(seen.order);
    return !data._hasLocalPagesAfter(ep, seen.length);
  }

  bool _hasLocalPagesAfter(int ep, int length) {
    try {
      return downloaded &&
          DownloadManager()
              .hasPagesAfter(downloadId, hasEp ? ep : 0, length);
    } catch (_) {
      return false; // The library is not available.
    }
  }

  Future<String> _resolveOnlineUrl(int ep, int page) async {
    final urls = _onlineEpUrls[ep] ??
        await (_onlineEpRequests[ep] ??= () async {
          try {
            final res = await loadEpNetwork(ep);
            if (res.error) {
              throw res.errorMessage ?? "Error";
            }
            _onlineEpUrls[ep] = res.data;
            return res.data;
          } finally {
            _onlineEpRequests.remove(ep);
          }
        }());
    if (page < 0 || page >= urls.length) {
      throw Exception("File not found");
    }
    return urls[page];
  }

  Future<Uint8List> _loadOnlineFallbackBytes(int ep, int page) async {
    final url = await _resolveOnlineUrl(ep, page);
    DownloadProgress? finished;
    await for (final progress in loadImageNetwork(ep, page, url)) {
      if (progress.finished) {
        finished = progress;
      }
    }
    if (finished == null) {
      throw Exception("Image load failed");
    }
    if (finished.data != null) {
      return finished.data!;
    }
    return await finished.getFile().readAsBytes();
  }

  Future<File?> _findLocalImage(int ep, int page) async {
    try {
      if (!downloaded) return null;
      final comic = await DownloadManager().getComicOrNull(downloadId);
      if (comic == null) return null;
      if (hasEp && !comic.downloadedEps.contains(ep - 1)) return null;
      final file = await DownloadManager()
          .getImageAsync(downloadId, hasEp ? ep : 0, page);
      if (await file.exists() && await file.length() > 0) {
        return file;
      }
    } catch (_) {
      // Missing file, shorter local chapter, or switching download DB.
    }
    return null;
  }

  /// Load image from local or network
  ///
  /// [page] starts from 0, [ep] starts from 1
  Stream<DownloadProgress> loadImage(int ep, int page, String url) async* {
    final local = await _findLocalImage(ep, page);
    if (local != null) {
      yield DownloadProgress(1, 1, "", local.path);
    } else {
      var targetUrl = url;
      if (targetUrl.isEmpty && _localEps.contains(ep)) {
        targetUrl = await _resolveOnlineUrl(ep, page);
      }
      yield* loadImageNetwork(ep, page, targetUrl);
    }
  }

  ImageProvider createImageProvider(int ep, int page, String url){
    if (_localEps.contains(ep)){
      return FileImageProvider(
        downloadId,
        hasEp ? ep : 0,
        page,
        fallback: () => _loadOnlineFallbackBytes(ep, page),
      );
    } else {
      return StreamImageProvider(() => loadImage(ep, page, url), buildImageKey(ep, page, url));
    }
  }

  String buildImageKey(int ep, int page, String url) => url;

  Future<Res<List<String>>> loadEpNetwork(int ep);

  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url);
}

class SeriesChapter {
  const SeriesChapter(this.data, this.ep, this.name);

  final ReadingData data;

  /// Chapter of [data], starts from 1.
  final int ep;

  final String name;
}

/// Reads separately downloaded comics as the chapters of one series.
///
/// Files, history and favorites stay with the comics, therefore a series can
/// be split again at any time.
class SeriesReadingData extends ReadingData {
  SeriesReadingData(this.title, this.chapters)
      : assert(chapters.isNotEmpty),
        eps = {for (var (i, c) in chapters.indexed) i.toString(): c.name};

  @override
  final String title;

  final List<SeriesChapter> chapters;

  @override
  final Map<String, String> eps;

  @override
  Set<(String, HistoryType)> get comicIds =>
      {for (final c in chapters) (c.data.id, c.data.historyType)};

  SeriesChapter _at(int order) =>
      chapters[(order - 1).clamp(0, chapters.length - 1)];

  @override
  (ReadingData, int) resolve(int order) => (_at(order).data, _at(order).ep);

  /// Where to continue: the comic of this series which was read last.
  (int ep, int page) get resume {
    History? latest;
    int index = 0;
    for (var (i, chapter) in chapters.indexed) {
      var history = chapter.data.history;
      if (history == null) continue;
      if (latest == null || history.time.isAfter(latest.time)) {
        latest = history;
        index = i;
      }
      if (identical(latest, history) && chapter.ep == history.ep) {
        index = i;
      }
    }
    if (latest == null) return (1, 0);
    if (latest.ep == 0 || latest.page == 0) {
      // No position: the comic was finished or is still at its first page.
      return identical(chapters[index].data, chapters.last.data)
          ? (1, 0)
          : (index + 1, 0);
    }
    return (index + 1, latest.page);
  }

  @override
  String get id => "series:$title";

  @override
  String get downloadId => chapters.first.data.downloadId;

  @override
  ComicType get type => ComicType.other;

  @override
  String get sourceKey => chapters.first.data.sourceKey;

  @override
  bool get hasEp => true;

  @override
  bool get downloaded => true;

  @override
  FavoriteType get favoriteType => chapters.first.data.favoriteType;

  @override
  Future<Res<List<String>>> loadEp(int ep) =>
      _at(ep).data.loadEp(_at(ep).ep);

  @override
  Stream<DownloadProgress> loadImage(int ep, int page, String url) =>
      _at(ep).data.loadImage(_at(ep).ep, page, url);

  @override
  ImageProvider createImageProvider(int ep, int page, String url) =>
      _at(ep).data.createImageProvider(_at(ep).ep, page, url);

  @override
  String buildImageKey(int ep, int page, String url) =>
      _at(ep).data.buildImageKey(_at(ep).ep, page, url);

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) =>
      _at(ep).data.loadEpNetwork(_at(ep).ep);

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) =>
      _at(ep).data.loadImageNetwork(_at(ep).ep, page, url);
}

class PicacgReadingData extends ReadingData {
  @override
  final String title;

  @override
  final String id;

  PicacgReadingData(this.title, this.id, List<String> epsList)
      : eps = {for (final (index, title) in epsList.indexed) '$index': title};

  @override
  final Map<String, String> eps;

  @override
  bool get hasEp => true;

  @override
  String get sourceKey => "picacg";

  @override
  ComicType get type => ComicType.picacg;

  @override
  String get downloadId => id;

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) {
    return PicacgNetwork().getComicContent(id, ep);
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    return ImageManager().getImage(url);
  }

  @override
  FavoriteType get favoriteType => FavoriteType.picacg;
}

class EhReadingData extends ReadingData {
  final Gallery gallery;

  EhReadingData(this.gallery);

  @override
  bool get hasEp => eps != null;

  @override
  String get sourceKey => "ehentai";

  @override
  ComicType get type => ComicType.ehentai;

  @override
  String get downloadId => getGalleryId(id);

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) {
    return Future.value(Res(List.filled(int.parse(gallery.maxPage), "")));
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    return ImageManager().getEhImageNew(gallery, page+1);
  }

  @override
  Map<String, String>? get eps => null;

  @override
  String get id => gallery.link;

  @override
  String get title => gallery.title;

  @override
  String buildImageKey(int ep, int page, String url) => "${gallery.link}$page";

  @override
  FavoriteType get favoriteType => FavoriteType.ehentai;
}

class JmReadingData extends ReadingData {
  @override
  final String title;

  @override
  final String id;

  /// Chapters are loaded ahead, therefore this is kept for each of them.
  final commentsLength = <int, int?>{};
  
  static Map<String, String> generateMap(List<String> epIds, List<String> epNames){
    if(epIds.length == epNames.length){
      return Map.fromIterables(epIds, epNames);
    } else {
      return Map.fromIterables(epIds, List.generate(epIds.length, (index) => "第${index+1}章"));
    }
  }

  JmReadingData(this.title, this.id, List<String> epIds, List<String> epNames)
      : eps = generateMap(epIds, epNames);

  @override
  bool get hasEp => true;

  @override
  String get sourceKey => "jm";

  @override
  ComicType get type => ComicType.jm;

  @override
  String get downloadId => "jm$id";

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) async{
    var res = await JmNetwork().getChapter(eps.keys.elementAtOrNull(ep-1) ?? id);
    commentsLength[ep] = res.subData;
    return res;
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    var bookId = "";
    for (int i = url.length - 1; i >= 0; i--) {
      if (url[i] == '/') {
        bookId = url.substring(i + 1, url.length - 5);
        break;
      }
    }
    return ImageManager().getJmImage(url, null,
        epsId: eps.keys.elementAtOrNull(ep-1) ?? id,
        scrambleId: "220980",
        bookId: bookId);
  }

  @override
  final Map<String, String> eps;

  @override
  String buildImageKey(int ep, int page, String url) => url.replaceAll(RegExp(r"\?.+"), "");

  @override
  FavoriteType get favoriteType => FavoriteType.jm;
}

class HitomiReadingData extends ReadingData {
  @override
  final String title;

  @override
  final String id;

  final List<HitomiFile> images;

  final String link;

  HitomiReadingData(this.title, this.id, this.images, this.link);

  @override
  Map<String, String>? get eps => null;

  @override
  bool get hasEp => false;

  @override
  String get sourceKey => "hitomi";

  @override
  ComicType get type => ComicType.hitomi;

  @override
  String get downloadId => "hitomi$id";

  @override
  String get favoriteId => link;

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) {
    return Future.value(Res(List.filled(images.length, "")));
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    return ImageManager().getHitomiImage(images[page], id);
  }

  @override
  String buildImageKey(int ep, int page, String url) => images[page].hash;

  @override
  FavoriteType get favoriteType => FavoriteType.hitomi;
}

class HtReadingData extends ReadingData {
  @override
  final String title;

  @override
  final String id;

  HtReadingData(this.title, this.id,);

  @override
  Map<String, String>? get eps => null;

  @override
  bool get hasEp => false;

  @override
  String get sourceKey => "htManga";

  @override
  ComicType get type => ComicType.htManga;

  @override
  String get downloadId => "Ht$id";

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) {
    return HtmangaNetwork().getImages(id);
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    return ImageManager().getImage(url);
  }

  @override
  FavoriteType get favoriteType => FavoriteType.htManga;
}

class NhentaiReadingData extends ReadingData {
  @override
  final String title;

  @override
  final String id;

  NhentaiReadingData(this.title, this.id);

  @override
  Map<String, String>? get eps => null;

  @override
  bool get hasEp => false;

  @override
  String get sourceKey => "nhentai";

  @override
  ComicType get type => ComicType.nhentai;

  @override
  String get downloadId => "nhentai$id";

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) {
    return NhentaiNetwork().getImages(id);
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    return ImageManager().getImage(url);
  }

  @override
  FavoriteType get favoriteType => FavoriteType.nhentai;
}

class CustomReadingData extends ReadingData{
  CustomReadingData(this.id, this.title, ComicSource? source, this.eps,
      [String? key]) : sourceKey = source?.key ?? key ?? "";

  /// Keep the key for local downloads and resolve the next chapter afresh.
  ComicSource? get source => ComicSource.find(sourceKey);

  @override
  String get downloadId => DownloadManager().generateId(sourceKey, id);

  @override
  final Map<String, String>? eps;

  @override
  bool get hasEp => eps != null;

  @override
  String id;

  @override
  final String title;

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) {
    final load = source?.loadComicPages;
    if (load == null) {
      return Future.value(const Res.error("Unknown Comic Source"));
    }
    return load(id, hasEp ? eps!.keys.elementAtOrNull(ep - 1) ?? id : null);
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    return ImageManager().getCustomImage(
        url,
        id,
        eps?.keys.elementAtOrNull(ep-1) ?? id,
        sourceKey
    );
  }

  @override
  final String sourceKey;

  @override
  ComicType get type => ComicType.other;

  @override
  String buildImageKey(int ep, int page, String url) =>
      ImageManager.customImageKey(
          sourceKey, id, eps?.keys.elementAtOrNull(ep - 1) ?? id, url);

  @override
  FavoriteType get favoriteType =>
      FavoriteType(source?.intKey ?? sourceKey.hashCode);
}
