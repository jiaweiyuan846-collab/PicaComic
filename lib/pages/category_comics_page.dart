import 'package:pica_comic/pages/source_view.dart';
import "package:flutter/material.dart";
import "package:pica_comic/comic_source/comic_source.dart";
import 'package:pica_comic/components/components.dart';
import "package:pica_comic/foundation/app.dart";
import 'package:pica_comic/network/base_comic.dart';
import "package:pica_comic/network/res.dart";
import "package:pica_comic/tools/translations.dart";

class CategoryComicsPage extends StatelessWidget {
  const CategoryComicsPage({
    required this.category,
    this.param,
    required this.categoryKey,
    super.key,
  });

  final String category;

  final String? param;

  final String categoryKey;

  @override
  Widget build(BuildContext context) => SourceView(builder: (_) {
        final source = ComicSource.sources
            .where((s) => s.categoryData?.key == categoryKey)
            .firstOrNull;
        final data = source?.categoryComicsData;
        return Scaffold(
          appBar: Appbar(title: Text(category)),
          body: source == null || data == null
              ? const Center(child: Text(SourceSession.retry))
              : _CategoryView(source.key, data, category, param),
        );
      });
}

class _CategoryView extends StatefulWidget {
  const _CategoryView(this.sourceKey, this.data, this.category, this.param);

  final String sourceKey;
  final CategoryComicsData data;
  final String category;
  final String? param;

  @override
  State<_CategoryView> createState() => _CategoryComicsPageState();
}

class _CategoryComicsPageState extends State<_CategoryView> {
  late final options = widget.data.options.where((element) =>
      element.options.isNotEmpty &&
      !element.notShowWhen.contains(widget.category) &&
      (element.showWhen?.contains(widget.category) ?? true)).toList();
  late final optionsValue = options.map((e) => e.options.keys.first).toList();

  @override
  Widget build(BuildContext context) {
    return _CategoryComicsList(
      key: ValueKey(
          "${widget.category} with ${widget.param} and $optionsValue"),
      loader: widget.data.load,
      category: widget.category,
      options: optionsValue,
      param: widget.param,
      header: buildOptions(),
      sourceKey: widget.sourceKey,
    );
  }

  Widget buildOptionItem(
      String text, String value, int group, BuildContext context) {
    return OptionChip(
      text: text,
      isSelected: value == optionsValue[group],
      onTap: () {
        if (value == optionsValue[group]) return;
        setState(() {
          optionsValue[group] = value;
        });
      },
    );
  }

  Widget buildOptions() {
    List<Widget> children = [];
    for (var optionList in options) {
      children.add(Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (var option in optionList.options.entries)
            buildOptionItem(
              option.value.tl,
              option.key,
              options.indexOf(optionList),
              context,
            )
        ],
      ));
      if (options.last != optionList) {
        children.add(const SizedBox(height: 8));
      }
    }
    return SliverToBoxAdapter(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [...children, const Divider()],
      ).paddingLeft(8).paddingRight(8),
    );
  }
}

class _CategoryComicsList extends ComicsPage<BaseComic> {
  const _CategoryComicsList({
    super.key,
    required this.loader,
    required this.category,
    required this.options,
    this.param,
    required this.header,
    required this.sourceKey,
  });

  final CategoryComicsLoader loader;

  final String category;

  final List<String> options;

  final String? param;

  @override
  final String sourceKey;

  @override
  final Widget header;

  @override
  Future<Res<List<BaseComic>>> getComics(int i) async {
    return await loader(category, param, options, i);
  }

  @override
  String? get tag => "$category with $param and $options";

  @override
  String? get title => null;
}
