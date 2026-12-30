import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../comic_source/comic_source.dart';
import '../components/components.dart' show isBlocked;
import '../foundation/image_loader/cached_image.dart';
import '../foundation/local_favorites.dart';
import '../library/search.dart';
import '../network/base_comic.dart';
import '../network/download.dart';
import '../network/eh_network/eh_models.dart';
import '../network/hitomi_network/hitomi_main_network.dart';
import '../network/hitomi_network/hitomi_models.dart';
import '../network/htmanga_network/models.dart';
import '../network/jm_network/jm_models.dart';
import '../network/nhentai_network/models.dart';
import '../network/picacg_network/models.dart';
import 'comic_page.dart';
import 'favorites/local_favorites.dart';

class _Version {
  final ComicSource source;
  final BaseComic comic;
  final FavoriteItem item;
  final bool saved, downloaded;
  final String downloadId;
  _Version(
    this.source,
    this.comic,
    this.item,
    this.saved,
    this.downloaded,
    this.downloadId,
  );
  VersionId get id => (source.key, comic.id);
  String get author {
    if (comic is JmComicBrief ||
        comic is ComicItemBrief ||
        comic is HitomiComicBrief) {
      return comic.subTitle;
    }
    return comic.tags
            .where((t) => t.startsWith('artist:'))
            .firstOrNull
            ?.substring(7) ??
        '';
  }

  late final language = languageOf(
    [
      comic.title,
      ...comic.tags,
      if (comic is NhentaiComicBrief || comic is HitomiComicBrief)
        comic.description,
    ].join(' '),
  );
  int? get pages => switch (comic) {
        ComicItemBrief c => c.pages,
        EhGalleryBrief c => c.pages,
        HtComicBrief c => c.pages,
        _ => null,
      };
  Edition get edition => Edition(id, comic.title, author, comic.cover, pages);
  String get summary => [
        source.name,
        language,
        if (pages != null && pages! > 0) '$pages 页' else '页数未知',
        saved ? '已收藏' : '未收藏',
        downloaded ? '已下载' : '未下载',
      ].join(' · ');

  static Future<_Version> read(ComicSource source, BaseComic comic) async {
    final item = comic is HitomiComicBrief
        ? FavoriteItem.fromHitomi(comic)
        : FavoriteItem.fromBaseComic(comic);
    final id = comic is HtComicBrief ? 'Ht${comic.id}' : item.toDownloadId();
    final saved =
        (await LocalFavoritesManager().findWithModel(item)).isNotEmpty;
    return _Version(
      source,
      comic,
      item,
      saved,
      DownloadManager().isExists(id),
      id,
    );
  }
}

class AllSearch extends StatefulWidget {
  const AllSearch(this.keyword, {super.key});
  final String keyword;
  @override
  State<AllSearch> createState() => _AllSearchState();
}

class _AllSearchState extends State<AllSearch> {
  late final text = TextEditingController(text: widget.keyword);
  late String _submitted = widget.keyword.trim();
  final sources = <ComicSource>[];
  final disabled = <String>{};
  final lanes = <SearchLane<_Version>>[];
  final selected = <VersionId>{};
  var groups = Groups();
  String language = '不限语言';
  bool saved = false, downloaded = false, ready = false;
  late SharedPreferences prefs;
  @override
  void initState() {
    super.initState();
    SessionGate.restored.addListener(_refreshSources);
    prepare();
  }

  Future<void> prepare() async {
    prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    disabled.addAll(prefs.getStringList('allSearch.disabled') ?? []);
    ready = true;
    _refreshSources();
  }

  void _refreshSources() {
    if (!ready) return;
    sources
      ..clear()
      ..addAll(ComicSource.sources.where(
          (s) => s.searchPageData?.loadPage != null || s.key == 'hitomi'));
    final order = prefs.getStringList('allSearch.order') ?? [];
    int rank(String key) =>
        order.contains(key) ? order.indexOf(key) : order.length;
    final original = sources.toList();
    sources.sort((a, b) {
      final byPriority = rank(a.key).compareTo(rank(b.key));
      return byPriority == 0
          ? original.indexOf(a).compareTo(original.indexOf(b))
          : byPriority;
    });
    _searchSubmitted();
  }

  @override
  void dispose() {
    SessionGate.restored.removeListener(_refreshSources);
    for (final lane in lanes) {
      lane.cancel();
    }
    text.dispose();
    super.dispose();
  }

  Fetch<_Version> loader(ComicSource initial, String query) {
    List<int>? ids;
    return (page, stale) async {
      final source = ComicSource.find(initial.key);
      final data = source?.searchPageData;
      if (source == null || data == null ||
          (source.key != 'hitomi' && data.loadPage == null)) {
        throw StateError(SourceSession.retry);
      }
      List<BaseComic> comics;
      int? last;
      if (source.key == 'hitomi') {
        if (ids == null) {
          final result = await HiNetwork().search(query);
          if (stale()) return (<_Version>[], 0);
          ids = result.data;
        }
        last = (ids!.length / 8).ceil();
        comics = [];
        final batch = ids!.skip((page - 1) * 8).take(8).toList();
        for (int i = 0; i < batch.length && !stale(); i += 4) {
          final rows = await Future.wait(
            batch
                .skip(i)
                .take(4)
                .map((id) => HiNetwork().getComicInfoBrief(id.toString())),
          );
          comics.addAll(rows.map((r) => r.data));
        }
      } else {
        final res = await data.loadPage!(
          query,
          page,
          data.searchOptions?.map((o) => o.defaultValue).toList() ?? [],
        );
        comics = res.data;
        last = int.tryParse(res.subData.toString());
      }
      final versions = <_Version>[];
      for (final comic in comics) {
        if (stale()) break;
        if (isBlocked(comic) == null) {
          versions.add(await _Version.read(source, comic));
        }
      }
      return (
        versions,
        last ?? (comics.isNotEmpty && versions.isEmpty ? page + 1 : null),
      );
    };
  }

  void refresh() {
    if (mounted) setState(() {});
  }

  void run() {
    if (!ready) return;
    _submitted = text.text.trim();
    _searchSubmitted();
  }

  void _searchSubmitted() {
    final query = _submitted;
    for (final lane in lanes) {
      lane.cancel();
    }
    lanes.clear();
    selected.clear();
    groups = Groups();
    for (final s in sources) {
      if (query.isEmpty || disabled.contains(s.key)) continue;
      final lane = SearchLane<_Version>(
        s.key,
        loader(s, query),
        (v) => v.id,
        refresh,
      );
      lanes.add(lane);
      unawaited(lane.more());
    }
    refresh();
  }

  Future<void> configure() async {
    final session = SourceSession();
    final order = sources.toList(), off = disabled.toSet();
    final apply = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('来源与优先级'),
          content: SizedBox(
            width: 400,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('越靠前越优先展示。搜索词会发送给勾选的来源。'),
                  for (final s in order)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(s.name),
                      value: !off.contains(s.key),
                      onChanged: (v) => update(() {
                        if (v == true) {
                          off.remove(s.key);
                        } else {
                          off.add(s.key);
                        }
                      }),
                      secondary: IconButton(
                        tooltip: '上移',
                        onPressed: s == order.first
                            ? null
                            : () => update(() {
                                  final i = order.indexOf(s);
                                  order.removeAt(i);
                                  order.insert(i - 1, s);
                                }),
                        icon: const Icon(Icons.arrow_upward),
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: order.every((s) => off.contains(s.key))
                  ? null
                  : () => Navigator.pop(context, true),
              child: const Text('应用'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || apply != true || !session.check()) return;
    sources
      ..clear()
      ..addAll(order);
    disabled
      ..clear()
      ..addAll(off);
    prefs.setStringList('allSearch.order', sources.map((s) => s.key).toList());
    prefs.setStringList('allSearch.disabled', disabled.toList());
    run();
  }

  Widget cover(_Version v) => SizedBox(
        width: 52,
        height: 72,
        child: Image(
          image: CachedImageProvider(v.comic.cover, sourceKey: v.source.key),
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => const Icon(Icons.menu_book_outlined),
        ),
      );

  Future<String> local(_Version v) async {
    if (!v.downloaded) return '画质未知 · 大小未知';
    try {
      final dm = DownloadManager();
      final data = await dm.getComicOrNull(v.downloadId);
      final size = data?.comicSize;
      String quality = '画质未知';
      try {
        final ep = (data?.downloadedEps.firstOrNull ?? 0) + 1;
        final page = await dm
            .getImageAsync(v.downloadId, ep, 0)
            .catchError((_) => dm.getImageAsync(v.downloadId, 0, 0));
        final buffer = await ui.ImmutableBuffer.fromFilePath(page.path);
        try {
          final image = await ui.ImageDescriptor.encoded(buffer);
          quality = '首页 ${image.width}×${image.height}';
          image.dispose();
        } finally {
          buffer.dispose();
        }
      } catch (_) {}
      return '$quality · ${size == null ? '大小未知' : '约 ${size.toStringAsFixed(1)} MiB'}';
    } catch (_) {
      return '画质未知 · 大小未知';
    }
  }

  Future<void> compare(List<_Version> entries) async {
    final meta = entries.map(local).toList();
    final choice = await showModalBottomSheet<_Version>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheet) => FractionallySizedBox(
        heightFactor: .78,
        child: ListView.builder(
          padding: const EdgeInsets.all(16),
          itemCount: entries.length + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return Text(
                '版本对比 · ${entries.length}',
                style: Theme.of(context).textTheme.titleLarge,
              );
            }
            final v = entries[index - 1];
            return Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        cover(v),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            v.comic.title,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ),
                      ],
                    ),
                    Text(v.author.isEmpty ? '作者未知' : v.author),
                    Text(v.summary),
                    FutureBuilder<String>(
                      future: meta[index - 1],
                      builder: (_, snap) => Text(snap.data ?? '读取本地信息…'),
                    ),
                    Wrap(
                      children: [
                        if (entries.length > 1)
                          TextButton(
                            onPressed: () {
                              groups.apart(v.id);
                              Navigator.pop(sheet);
                              refresh();
                            },
                            child: const Text('拆出此版本'),
                          ),
                        FilledButton.tonal(
                          onPressed: () => Navigator.pop(sheet, v),
                          child: const Text('进入详情 · 阅读 / 下载'),
                        ),
                        TextButton(
                          onPressed: v.downloaded
                              ? null
                              : () => downloadFavorites([v.item]),
                          child: Text(v.downloaded ? '已下载' : '直接下载'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
    if (!mounted || choice == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ComicPage(
          sourceKey: choice.source.key,
          id: choice.comic.id,
          cover: choice.comic.cover,
        ),
      ),
    );
    if (!mounted) return;
    for (final lane in lanes.toList()) {
      for (final v in entries.where((e) => e.source.key == lane.source)) {
        if (!lane.cancelled) {
          lane.items[v.id] = await _Version.read(v.source, v.comic);
        }
      }
    }
    refresh();
  }

  @override
  Widget build(BuildContext context) {
    final entries = {for (final lane in lanes) ...lane.items};
    final results = groups.build(
      entries.values
          .where(
            (v) =>
                (!saved || v.saved) &&
                (!downloaded || v.downloaded) &&
                (language == '不限语言' || v.language == language),
          )
          .map((v) => v.edition),
    );
    return Scaffold(
      appBar: AppBar(
        title: TextField(
          controller: text,
          decoration: const InputDecoration(
            hintText: '全部来源搜索',
            border: InputBorder.none,
          ),
          onSubmitted: (_) => run(),
          textInputAction: TextInputAction.search,
        ),
        actions: [
          IconButton(
            tooltip: '搜索',
            icon: const Icon(Icons.search),
            onPressed: ready ? run : null,
          ),
          IconButton(
            tooltip: '来源与优先级',
            icon: const Icon(Icons.tune),
            onPressed: ready ? configure : null,
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  DropdownButton<String>(
                    value: language,
                    items: [
                      for (final name in ['不限语言', '中文', '日文', '英文', '韩文', '未知'])
                        DropdownMenuItem(value: name, child: Text(name)),
                    ],
                    onChanged: (v) => setState(() {
                      language = v!;
                      selected.clear();
                    }),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    label: const Text('已收藏'),
                    selected: saved,
                    onSelected: (v) => setState(() {
                      saved = v;
                      selected.clear();
                    }),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    label: const Text('已下载'),
                    selected: downloaded,
                    onSelected: (v) => setState(() {
                      downloaded = v;
                      selected.clear();
                    }),
                  ),
                  if (lanes.any((l) => l.busy))
                    TextButton(
                      onPressed: () {
                        for (final l in lanes) {
                          l.cancel();
                        }
                        refresh();
                      },
                      child: const Text('停止'),
                    ),
                ],
              ),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final l in lanes)
                    Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: ActionChip(
                        label: Text(
                          '${ComicSource.find(l.source)?.name} ${l.items.length} · ${l.cancelled ? '已停止' : l.busy ? '加载中' : l.failure != null ? '${l.failure} 重试' : l.done ? '到底了' : '第 ${l.next} 页'}',
                        ),
                        onPressed:
                            l.busy || l.done || l.cancelled ? null : l.more,
                      ),
                    ),
                ],
              ),
            ),
            if (selected.isNotEmpty)
              Wrap(
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: () => setState(selected.clear),
                    child: const Text('取消选择'),
                  ),
                  FilledButton.icon(
                    icon: const Icon(Icons.download),
                    onPressed: () async {
                      // One version of every chosen work, by source priority.
                      final items = [
                        for (final ids in results)
                          if (ids.any(selected.contains))
                            entries[ids.firstWhere(selected.contains)]!.item
                      ];
                      if (await downloadFavorites(items) && mounted) {
                        setState(selected.clear);
                      }
                    },
                    label: Text(
                        '下载 ${results.where((ids) => ids.any(selected.contains)).length} 本'),
                  ),
                  FilledButton(
                    onPressed: selected.length < 2
                        ? null
                        : () => setState(() {
                              groups.together(selected);
                              selected.clear();
                            }),
                    child: Text('本次合并 ${selected.length} 个版本'),
                  ),
                ],
              ),
            Expanded(
              child: ListView.builder(
                padding: const EdgeInsets.all(8),
                itemCount: results.length + 2,
                itemBuilder: (context, i) {
                  if (i == 0) {
                    return Padding(
                      padding: const EdgeInsets.all(8),
                      child: Text(
                        lanes.isEmpty
                            ? '输入关键词，选择来源后搜索'
                            : '${results.length} 组 · 点击对比，长按多选下载或合并 · 语言据标签推测',
                      ),
                    );
                  }
                  if (i > results.length) {
                    return TextButton(
                      onPressed:
                          lanes.any((l) => !l.done && !l.busy && !l.cancelled)
                              ? () {
                                  for (final l in lanes) {
                                    l.more();
                                  }
                                }
                              : null,
                      child: const Text('加载更多 / 重试失败来源'),
                    );
                  }
                  final ids = results[i - 1], v = entries[ids.first]!;
                  void toggle() => setState(() {
                        if (selected.containsAll(ids)) {
                          selected.removeAll(ids);
                        } else {
                          selected.addAll(ids);
                        }
                      });
                  return Card(
                    child: ListTile(
                      selected: selected.containsAll(ids),
                      leading: cover(v),
                      title: Text(
                        v.comic.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        [
                          if (v.author.isNotEmpty) v.author,
                          v.summary,
                        ].join('\n'),
                      ),
                      trailing: Text('${ids.length} 版'),
                      onLongPress: toggle,
                      onTap: selected.isNotEmpty
                          ? toggle
                          : () =>
                              compare(ids.map((id) => entries[id]!).toList()),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
