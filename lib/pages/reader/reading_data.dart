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

  History? _history;

  /// 章节数, 没有章节时为0
  int? get chapterCount => hasEp ? eps?.length : 0;

  bool isLastChapter(int ep) => !hasEp || ep == chapterCount;

  History? get history => _history ??= _findHistory();

  /// 旧记录没有[History.finished], 须在阅读位置改变之前推断
  History? _findHistory() {
    final history = HistoryManager().findSync(id);
    return history?..finished = history.isFinished(chapterCount);
  }

  /// Creates the history when [historyModel] is known.
  History? ensureHistory() {
    if (history == null && historyModel != null) {
      HistoryManager().addHistory(
          History.fromModel(model: historyModel!, ep: 0, page: 0));
      _history = _findHistory();
    }
    return _history;
  }

  bool? _lastDownloaded;

  /// Refreshes [downloadedEps] from [DownloadManager]. Returns whether local
  /// availability of this comic changed.
  Future<bool> refreshDownloaded() async {
    final exists = downloaded;
    final nextEps = exists && hasEp
        ? ((await DownloadManager().getComicOrNull(downloadId))
                ?.downloadedEps ??
            const <int>[])
        : const <int>[];
    final prevExists = _lastDownloaded;
    _lastDownloaded = exists;
    final prevSet = downloadedEps.toSet();
    final nextSet = nextEps.toSet();
    final epsChanged =
        prevSet.length != nextSet.length || !prevSet.containsAll(nextSet);
    if (epsChanged) {
      downloadedEps = List<int>.from(nextEps);
    }
    return epsChanged || (prevExists != null && prevExists != exists);
  }

  bool checkEpDownloaded(int ep) {
    return !hasEp || downloadedEps.contains(ep-1);
  }

  Future<Res<List<String>>> loadEp(int ep) async {
    if (_lastDownloaded == null || (downloaded && !checkEpDownloaded(ep))) {
      await refreshDownloaded();
    }
    if (downloaded && checkEpDownloaded(ep)){
      int length;
      if(hasEp) {
        length = await DownloadManager().getEpLength(downloadId, ep);
      } else {
        length = await DownloadManager().getComicLength(downloadId);
      }
      return Res(List.filled(length, ""));
    } else {
      return await loadEpNetwork(ep);
    }
  }

  /// Load image from local or network
  ///
  /// [page] starts from 0, [ep] starts from 1
  Stream<DownloadProgress> loadImage(int ep, int page, String url) async* {
    if (downloaded && checkEpDownloaded(ep)) {
      yield DownloadProgress(
          1, 1, "", DownloadManager().getImage(downloadId, hasEp ? ep : 0, page).path);
    } else {
      yield* loadImageNetwork(ep, page, url);
    }
  }

  ImageProvider createImageProvider(int ep, int page, String url){
    if (downloaded && checkEpDownloaded(ep)){
      return FileImageProvider(downloadId, hasEp ? ep : 0, page);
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
  Future<bool> refreshDownloaded() async {
    var changed = false;
    for (final book in {for (final c in chapters) c.data}) {
      if (await book.refreshDownloaded()) changed = true;
    }
    return changed;
  }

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
      : eps = {for (var e in epsList) e: e};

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
  CustomReadingData(this.id, this.title, this.source, this.eps, [this._key]);

  final ComicSource? source;

  /// Downloads stay readable after their source was removed.
  final String? _key;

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
    if(source == null) {
      return Future.value(const Res.error("Unknown Comic Source"));
    }
    if(hasEp){
      return source!.loadComicPages!(id, eps!.keys.elementAtOrNull(ep-1) ?? id);
    } else {
      return source!.loadComicPages!(id, null);
    }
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
  String get sourceKey => source?.key ?? _key ?? "";

  @override
  ComicType get type => ComicType.other;

  @override
  String buildImageKey(int ep, int page, String url) =>
      "$sourceKey$id${eps?.keys.elementAtOrNull(ep-1) ?? id}$url";

  @override
  FavoriteType get favoriteType =>
      FavoriteType(source?.intKey ?? sourceKey.hashCode);
}
