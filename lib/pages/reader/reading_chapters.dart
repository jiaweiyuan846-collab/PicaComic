part of pica_reader;

/// A chapter whose pages are known.
class ReaderChapter {
  ReaderChapter._(this.order, this.urls, this.start);

  final int order;

  final List<String> urls;

  /// Index of the first page, see [ChapterWindow].
  final int start;

  /// Index after the last page, where the gap to the next chapter is.
  int get end => start + urls.length;
}

/// The chapters loaded so far, laid out one after another.
///
/// Every page has an index that never changes while chapters are added on
/// either side, it is negative for chapters added in front. Therefore the list
/// showing them neither moves nor rebuilds its pages. Two chapters are separated
/// by one index, the gap.
class ChapterWindow {
  ChapterWindow(
      {required this.count, required this.fetch, required this.onChange});

  /// How many chapters the comic has.
  final int count;

  final Future<Res<List<String>>> Function(int order) fetch;

  /// Called when a chapter was added, or could not be.
  final void Function() onChange;

  final _chapters = <ReaderChapter>[];

  var _requests = <int, Future<Res<List<String>>>>{};

  var _extending = <int>{};

  final _errors = <int, String>{};

  /// Changes when the indices lose their meaning.
  int epoch = 0;

  bool _closed = false;

  bool get isEmpty => _chapters.isEmpty;

  ReaderChapter get first => _chapters.first;

  ReaderChapter get last => _chapters.last;

  ReaderChapter? operator [](int order) {
    if (isEmpty || order < first.order || order > last.order) return null;
    return _chapters[order - first.order];
  }

  /// Why the chapter next to the loaded ones is missing.
  String? errorOf(int order) => _errors[order];

  /// The page at [index], starts from 0. Null for a gap.
  (ReaderChapter, int)? pageAt(int index) {
    for (final chapter in _chapters) {
      if (index >= chapter.start && index < chapter.end) {
        return (chapter, index - chapter.start);
      }
    }
    return null;
  }

  /// The chapter which begins after the gap at [index].
  int chapterAfterGap(int index) {
    for (final chapter in _chapters) {
      if (index < chapter.start) return chapter.order;
    }
    return last.order + 1;
  }

  /// Pages of a chapter. Simultaneous requests share one result.
  Future<Res<List<String>>> load(int order) {
    final loaded = this[order];
    if (loaded != null) return Future.value(Res(loaded.urls));
    final requests = _requests;
    return requests[order] ??= () async {
      try {
        final res = await fetch(order);
        if (res.success && res.data.isEmpty) {
          return Res<List<String>>.error("章节中没有图片".tl);
        }
        return res;
      } catch (e) {
        // e.g. the downloaded chapter was deleted
        return Res<List<String>>.error(e.toString());
      } finally {
        requests.remove(order);
      }
    }();
  }

  /// Keeps the other chapters only if [order] is one of them.
  void open(int order, List<String> urls) {
    if (_closed || this[order] != null) return;
    clear();
    _chapters.add(ReaderChapter._(order, urls, 0));
  }

  void clear() {
    epoch++;
    _chapters.clear();
    _errors.clear();
    _extending = {};
    _requests = {};
    _images.values.forEach(_release);
    _images.clear();
  }

  /// Nothing is added any more, requests which are still running are ignored.
  void close() {
    _closed = true;
    epoch++;
    _images.values.forEach(_release);
    _images.clear();
  }

  /// Adds the chapter before or after the loaded ones.
  Future<void> extend(int order, {bool retry = false}) async {
    if (_closed || isEmpty || order < 1 || order > count) return;
    if (order != first.order - 1 && order != last.order + 1) return;
    if (_extending.contains(order)) return;
    if (_errors.containsKey(order) && !retry) return;
    final current = epoch;
    _extending.add(order);
    // [onChange] may ask for this chapter, too.
    if (_errors.remove(order) != null) onChange();
    final res = await load(order);
    if (current != epoch) return;
    _extending.remove(order);
    if (res.error) {
      _errors[order] = res.errorMessage ?? "未知错误".tl;
    } else if (order == last.order + 1) {
      _chapters.add(ReaderChapter._(order, res.data, last.end + 1));
    } else {
      _chapters.insert(0,
          ReaderChapter._(order, res.data, first.start - 1 - res.data.length));
    }
    onChange();
  }

  /// Pages whose image was requested, by their index.
  final _images = <int, ImageProvider>{};

  void trackImage(int index, ImageProvider image) => _images[index] = image;

  /// Forgets the decoded images which are far away from [index]. Reading on
  /// must not fill the memory; they come back from the disk.
  void releaseImages(int index, {required int before, required int after}) {
    _images.removeWhere((i, image) {
      if (i >= index - before && i <= index + after) return false;
      _release(image);
      return true;
    });
  }

  static void _release(ImageProvider image) {
    // Images on the screen stay alive, their widgets hold them.
    PaintingBinding.instance.imageCache.evict(image, includeLive: false);
    if (image is BaseImageProvider) BaseImageProvider.evictData(image.key);
  }
}

/// Shown between two chapters, and where the comic ends.
class ChapterGap extends StatelessWidget {
  const ChapterGap(
      {required this.data,
      required this.window,
      required this.order,
      this.backwards = false,
      super.key});

  final ReadingData data;

  final ChapterWindow window;

  /// The chapter which is entered here.
  final int order;

  /// [order] is the chapter before the one being read.
  final bool backwards;

  @override
  Widget build(BuildContext context) {
    final color = appdata.appSettings.useDarkBackground
        ? Colors.white70
        : Theme.of(context).colorScheme.onSurfaceVariant;
    final error = window.errorOf(order);
    final name = data.eps?.values.elementAtOrNull(order - 1) ?? "";
    final List<Widget> children;
    if (order > window.count) {
      children = [_title("已读完".tl, color)];
    } else if (window[order] != null) {
      children = [_title(name, color)];
    } else if (error != null) {
      children = [
        _title(name, color),
        const SizedBox(height: 8),
        Text("${(backwards ? "上一章加载失败" : "下一章加载失败").tl}: $error",
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: color)),
        const SizedBox(height: 8),
        Listener(
          onPointerDown: (_) => TapController.ignoreNextTap = true,
          child: FilledButton.tonal(
            onPressed: () => window.extend(order, retry: true),
            child: Text("重试".tl),
          ),
        ),
      ];
    } else {
      children = [
        _title(name, color),
        const SizedBox(height: 10),
        SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2, color: color),
        ),
      ];
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 80),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: children,
        ),
      ),
    );
  }

  Widget _title(String text, Color color) {
    final line = Expanded(
        child:
            Divider(color: color.withOpacity(0.3), indent: 12, endIndent: 12));
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        line,
        Flexible(
          flex: 4,
          child: Text(text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14, color: color)),
        ),
        line,
      ],
    );
  }
}
