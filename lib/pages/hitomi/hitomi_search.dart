import 'dart:math';

import 'package:flutter/material.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_main_network.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:shimmer_animation/shimmer_animation.dart';

import '../../foundation/app.dart';
import '../../network/res.dart';
import '../download_selection.dart';

class SearchPageComicList extends StatefulWidget {
  const SearchPageComicList(
      {super.key,
      required this.keyword,
      required this.head,
      required this.selection});

  final DownloadSelection selection;

  final String keyword;

  final Widget head;

  @override
  State<SearchPageComicList> createState() => _SearchPageComicListState();
}

class _SearchPageComicListState
    extends LoadingState<SearchPageComicList, List<int>> {
  @override
  Widget buildContent(BuildContext context, List<int> data) {
    return SmoothCustomScrollView(
      slivers: [
        widget.head,
        SliverGrid(
          delegate: SliverChildBuilderDelegate(
            (context, index) => HitomiComicTileDynamicLoading(
              data[index],
              selection: widget.selection,
            ),
            childCount: data.length,
          ),
          gridDelegate: SliverGridDelegateWithComics(),
        ),
      ],
    );
  }

  @override
  Future<Res<List<int>>> loadData() {
    return HiNetwork().search(widget.keyword);
  }
}

class HitomiSearchPage extends StatefulWidget {
  const HitomiSearchPage(this.keyword, {Key? key}) : super(key: key);
  final String keyword;

  @override
  State<HitomiSearchPage> createState() => _HitomiSearchPageState();
}

class _HitomiSearchPageState extends State<HitomiSearchPage> {
  late String keyword;
  var controller = TextEditingController();
  final selection = DownloadSelection();

  @override
  void initState() {
    keyword = widget.keyword;
    controller.text = keyword;
    super.initState();
  }

  @override
  void dispose() {
    controller.dispose();
    selection.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      bottomNavigationBar: SelectionBar(
        selection,
        comics: () => selection.seen.values,
      ),
      body: SearchPageComicList(
        keyword: keyword,
        key: Key(keyword),
        selection: selection,
        head: SliverPersistentHeader(
          floating: true,
          delegate: _SliverAppBarDelegate(
            minHeight: 60,
            maxHeight: 0,
            child: FloatingSearchBar(
              onSearch: (s) {
                if (s == "" || s == keyword) return;
                setState(() {
                  keyword = s;
                  selection.reset();
                });
              },
              controller: controller,
              trailing: SelectionButton(selection),
            ),
          ),
        ),
      ).paddingTop(context.padding.top),
    );
  }
}

class _SliverAppBarDelegate extends SliverPersistentHeaderDelegate {
  _SliverAppBarDelegate(
      {required this.child, required this.maxHeight, required this.minHeight});

  final double minHeight;
  final double maxHeight;
  final Widget child;

  @override
  Widget build(
      BuildContext context, double shrinkOffset, bool overlapsContent) {
    return SizedBox.expand(
      child: child,
    );
  }

  @override
  double get maxExtent => minHeight;

  @override
  double get minExtent => max(maxHeight, minHeight);

  @override
  bool shouldRebuild(SliverPersistentHeaderDelegate oldDelegate) {
    return maxHeight != oldDelegate.maxExtent ||
        minHeight != oldDelegate.minExtent;
  }
}

class HitomiComicTileDynamicLoading extends StatefulWidget {
  const HitomiComicTileDynamicLoading(this.id,
      {Key? key, this.addonMenuOptions, this.selection})
      : super(key: key);
  final int id;

  final DownloadSelection? selection;

  final List<ComicTileMenuOption>? addonMenuOptions;

  @override
  State<HitomiComicTileDynamicLoading> createState() =>
      _HitomiComicTileDynamicLoadingState();
}

class _HitomiComicTileDynamicLoadingState
    extends State<HitomiComicTileDynamicLoading> {
  static final cache = <int, HitomiComicBrief>{};

  HitomiComicBrief? comic;

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void didUpdateWidget(HitomiComicTileDynamicLoading oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id) load();
  }

  void load() async {
    final id = widget.id;
    comic = cache[id];
    if (comic != null) return;
    final res = await HiNetwork().getComicInfoBrief(id.toString());
    if (res.error) {
      if (mounted) showToast(message: res.errorMessage!);
      return;
    }
    cache[id] = res.data;
    if (mounted && id == widget.id) {
      setState(() {
        comic = res.data;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final comic = this.comic;
    if (comic == null) return buildLoadingWidget();
    final tile = buildComicTile(context, comic, 'hitomi',
        addonMenuOptions: widget.addonMenuOptions);
    final selection = widget.selection;
    return selection == null
        ? tile
        : SelectableComic(selection: selection, comic: comic, child: tile);
  }

  Widget buildPlaceHolder() {
    return const ComicTilePlaceholder();
  }

  Widget buildLoadingWidget() {
    return Shimmer(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: buildPlaceHolder(),
    );
  }
}
