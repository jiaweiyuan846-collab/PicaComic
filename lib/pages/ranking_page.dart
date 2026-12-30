import 'package:pica_comic/pages/source_view.dart';
import "package:flutter/material.dart";
import "package:pica_comic/comic_source/comic_source.dart";
import "package:pica_comic/components/components.dart";
import "package:pica_comic/foundation/app.dart";
import "package:pica_comic/network/res.dart";
import "package:pica_comic/tools/translations.dart";
import 'package:pica_comic/network/base_comic.dart';

class RankingPage extends StatelessWidget {
  const RankingPage({required this.sourceKey, super.key});

  final String sourceKey;

  @override
  Widget build(BuildContext context) => SourceView(builder: (_) {
        final data = ComicSource.find(sourceKey)?.categoryComicsData?.rankingData;
        return Scaffold(
          appBar: Appbar(title: Text("排行榜".tl)),
          body: data == null || data.options.isEmpty
              ? const Center(child: Text(SourceSession.retry))
              : _RankingView(sourceKey, data),
        );
      });
}

class _RankingView extends StatefulWidget {
  const _RankingView(this.sourceKey, this.data);

  final String sourceKey;
  final RankingData data;

  @override
  State<_RankingView> createState() => _RankingPageState();
}

class _RankingPageState extends State<_RankingView> {
  late String optionValue = widget.data.options.keys.first;

  @override
  Widget build(BuildContext context) {
    return _CustomCategoryComicsList(
      key: ValueKey("RankingPage with $optionValue"),
      loader: widget.data.load,
      optionValue: optionValue,
      header: buildOptions(),
      sourceKey: widget.sourceKey,
    );
  }

  Widget buildOptionItem(String text, String value, BuildContext context) {
    return OptionChip(
      text: text,
      isSelected: value == optionValue,
      onTap: () {
        if (value == optionValue) return;
        setState(() {
          optionValue = value;
        });
      },
    );
  }

  Widget buildOptions() {
    List<Widget> children = [];
    children.add(Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (var option in widget.data.options.entries)
          buildOptionItem(option.value.tl, option.key, context)
      ],
    ));
    return SliverToBoxAdapter(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [...children, const Divider()],
      ).paddingLeft(8).paddingRight(8),
    );
  }
}

class _CustomCategoryComicsList extends ComicsPage<BaseComic> {
  const _CustomCategoryComicsList({
    super.key,
    required this.loader,
    required this.optionValue,
    required this.header,
    required this.sourceKey,
  });

  final Future<Res<List<BaseComic>>> Function(String option, int page) loader;

  final String optionValue;

  @override
  final String sourceKey;

  @override
  final Widget header;

  @override
  Future<Res<List<BaseComic>>> getComics(int i) async {
    return await loader(optionValue, i);
  }

  @override
  String? get tag => "$sourceKey RankingPage with $optionValue";

  @override
  String? get title => null;
}
