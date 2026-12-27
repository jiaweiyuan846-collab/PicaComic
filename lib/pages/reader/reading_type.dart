part of pica_reader;

typedef ReadingType = ComicType;

enum ReadingMethod {
  leftToRight,
  rightToLeft,
  topToBottom,
  topToBottomContinuously,
  twoPage,
  twoPageReversed;

  static ReadingMethod get current =>
      values[int.parse(appdata.settings[9]) - 1];

  bool get isTwoPage => this == ReadingMethod.twoPage
      || this == ReadingMethod.twoPageReversed;

  bool get useComicImage => this == ReadingMethod.topToBottomContinuously ||
      this == ReadingMethod.twoPage || this == ReadingMethod.twoPageReversed;

  static bool get singlePageForFirstScreen => appdata.implicitData[1] == '1';

  /// 图片所在的页, [page]从1开始
  int galleryPageOf(int page, [bool? singlePageForFirstScreen]) {
    if (!isTwoPage) return page;
    return (singlePageForFirstScreen ?? ReadingMethod.singlePageForFirstScreen)
        ? page ~/ 2 + 1
        : (page + 1) ~/ 2;
  }
}