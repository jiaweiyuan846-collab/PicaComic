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
}