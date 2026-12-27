part of pica_reader;

const _kMinAutoScrollSpeed = 20;

const _kMaxAutoScrollSpeed = 600;

const _kAutoScrollSpeedStep = 20;

/// 自动滚动速度, 单位为逻辑像素每秒
int get autoScrollSpeed => (int.tryParse(appdata.settings[91]) ?? 120)
    .clamp(_kMinAutoScrollSpeed, _kMaxAutoScrollSpeed);

set autoScrollSpeed(int value) => appdata.settings[91] =
    value.clamp(_kMinAutoScrollSpeed, _kMaxAutoScrollSpeed).toString();

extension AutoScroll on ComicReadingPageLogic {
  /// 屏幕上的内容都已显示时为[ComicImageStatus.loaded], 此时才能继续滚动. 滚过未显示
  /// 的内容会让用户错过它
  ComicImageStatus get _screenStatus {
    final items = itemScrollListener.itemPositions.value;
    if (items.isEmpty) return ComicImageStatus.loading;
    final next = chapters.last.order + 1;
    final atNextChapter = autoNextChapter &&
        next <= chapterCount &&
        items.any((e) => e.index >= chapters.last.end);
    final waiting =
        visibleImages.where((e) => !_isImageLoaded(e.$1, e.$2)).toList();
    if (atNextChapter && chapters.errorOf(next) != null ||
        waiting.any(
            (e) => _hasImageStatus(e.$1, e.$2, ComicImageStatus.failed))) {
      return ComicImageStatus.failed;
    }
    return atNextChapter || waiting.isNotEmpty
        ? ComicImageStatus.loading
        : ComicImageStatus.loaded;
  }

  /// 重新加载屏幕上失败的图片和加载失败的下一章
  void _retryFailed() {
    for (final (chapter, page) in visibleImages) {
      final owners = {...?_imageStatus[chapter.start + page]};
      owners.forEach((owner, status) {
        if (status == ComicImageStatus.failed && owner is _ComicImageState) {
          owner._resolveImage();
        }
      });
    }
    final next = chapters.last.order + 1;
    if (autoNextChapter && chapters.errorOf(next) != null) {
      chapters.extend(next, retry: true);
    }
  }

  /// 每帧调用, 按经过的时间向下滚动
  void _autoScroll(Duration passed) {
    if (!autoScrolling || isLoading || urls.isEmpty) return;
    if (tools || !scrollController.hasClients) return;
    if (TapController.fingers > 0) {
      _heldTime += passed;
      return;
    }
    final position = scrollController.position;
    // 松手后的惯性滚动和滚轮的动画尚未结束
    if (position.isScrollingNotifier.value) return;
    if (_screenStatus != ComicImageStatus.loaded) return;
    leaveGoal();
    if (isFinished) {
      onScrollPastEnd();
      stopAutoReading();
      _openNextBookLater();
      return;
    }
    _keepDisplayOn();
    // 卡顿之后不能一下跳过很远
    final seconds = min(passed.inMicroseconds, 100000) / 1000000;
    _jumpToPixels(min(position.pixels + autoScrollSpeed * seconds,
        position.maxScrollExtent));
  }
}

/// 小条无人操作这么久后收起, 只留下停止按钮
const _kAutoScrollBarTimeout = Duration(seconds: 3);

/// 正在自动滚动时显示的小条, 用于调整快慢和停止. 滚动由它的[Ticker]驱动, 阅读器退出或
/// 被其它页面遮挡后不再滚动
class AutoScrollBar extends StatefulWidget {
  const AutoScrollBar({super.key});

  @override
  State<AutoScrollBar> createState() => _AutoScrollBarState();
}

class _AutoScrollBarState extends State<AutoScrollBar>
    with SingleTickerProviderStateMixin {
  final logic = StateController.find<ComicReadingPageLogic>();

  late final _ticker = createTicker(_onTick);

  Duration _lastTick = Duration.zero;

  ModalRoute? _route;

  var _status = ComicImageStatus.loaded;

  bool _hidden = false;

  /// 手指或鼠标在小条上, 此时不收起
  bool _pressed = false, _hovered = false;

  Duration _loadingTime = Duration.zero;

  @override
  void initState() {
    super.initState();
    _ticker.start();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  void _onTick(Duration elapsed) {
    final passed = elapsed - _lastTick;
    _lastTick = elapsed;
    // 设置, 章节列表和选图的弹窗打开时等待
    if (_route?.isCurrent == false) {
      logic._barIdleTime = Duration.zero;
      return;
    }
    logic._autoScroll(passed);
    if (!mounted || !logic.autoScrolling || logic.isLoading) return;
    var status = logic._screenStatus;
    if (status == ComicImageStatus.loading) {
      // 图片很快就能显示时不必提示
      _loadingTime += passed;
      if (_loadingTime < const Duration(milliseconds: 300)) status = _status;
    } else {
      _loadingTime = Duration.zero;
    }
    if (_pressed || _hovered || logic.tools) {
      logic._barIdleTime = Duration.zero;
    } else if (status == ComicImageStatus.loaded) {
      logic._barIdleTime += passed;
    }
    final collapsed = status == ComicImageStatus.loaded &&
        logic._barIdleTime >= _kAutoScrollBarTimeout;
    if (status != _status ||
        logic.tools != _hidden ||
        collapsed != logic._barCollapsed) {
      setState(() {
        _status = status;
        _hidden = logic.tools;
        logic._barCollapsed = collapsed;
      });
    }
  }

  void _changeSpeed(int offset) {
    setState(() => autoScrollSpeed += offset);
    logic._barIdleTime = Duration.zero;
    appdata.updateSettings();
  }

  Widget _buildStatus(ColorScheme colors) => switch (_status) {
        ComicImageStatus.loaded => Text("${autoScrollSpeed}px/s"),
        ComicImageStatus.loading => Text("等待加载".tl),
        ComicImageStatus.failed => TextButton(
            onPressed: logic._retryFailed,
            style: TextButton.styleFrom(padding: EdgeInsets.zero),
            child: Row(
              children: [
                Icon(Icons.error_outline, size: 18, color: colors.error),
                const SizedBox(width: 4),
                Text("重试".tl),
              ],
            ),
          ),
      };

  @override
  Widget build(BuildContext context) {
    // 须始终为[Positioned], 否则阅读器的[Stack]会随它缩小
    if (_hidden) return const Positioned(left: 0, child: SizedBox());
    final colors = Theme.of(context).colorScheme;
    final collapsed = logic._barCollapsed;
    return Positioned(
      right: 12 + MediaQuery.of(context).padding.right,
      bottom: 12 + MediaQuery.of(context).padding.bottom,
      child: Listener(
        // 不触发阅读器的点按翻页
        onPointerDown: (_) {
          TapController.ignoreNextTap = true;
          _pressed = true;
        },
        onPointerUp: (_) => _pressed = false,
        onPointerCancel: (_) => _pressed = false,
        child: Material(
          // 不透明并且有描边, 在深色和浅色的图片上都能看清
          color: colors.surfaceContainerHigh,
          elevation: 2,
          shape: StadiumBorder(side: BorderSide(color: colors.outline)),
          child: MouseRegion(
            onEnter: (_) => _hovered = true,
            onExit: (_) => _hovered = false,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _Fold(
                  open: _status == ComicImageStatus.loaded && !collapsed,
                  child: IconButton(
                    tooltip: "调慢".tl,
                    icon: const Icon(Icons.remove),
                    onPressed: autoScrollSpeed > _kMinAutoScrollSpeed
                        ? () => _changeSpeed(-_kAutoScrollSpeedStep)
                        : null,
                  ),
                ),
                _Fold(
                  open: !collapsed,
                  child: AnimatedPadding(
                    duration: _Fold.duration,
                    curve: Curves.easeInOut,
                    padding: _status == ComicImageStatus.loaded
                        ? EdgeInsets.zero
                        : const EdgeInsets.only(left: 16, right: 4),
                    child: SizedBox(
                      width: 64,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: _buildStatus(colors),
                      ),
                    ),
                  ),
                ),
                _Fold(
                  open: _status == ComicImageStatus.loaded && !collapsed,
                  child: IconButton(
                    tooltip: "调快".tl,
                    icon: const Icon(Icons.add),
                    onPressed: autoScrollSpeed < _kMaxAutoScrollSpeed
                        ? () => _changeSpeed(_kAutoScrollSpeedStep)
                        : null,
                  ),
                ),
                IconButton.filled(
                  tooltip: "停止自动滚动".tl,
                  icon: const Icon(Icons.stop),
                  onPressed: logic.stopAutoReading,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 横向收起[child], 收起后不占位置也不能操作
class _Fold extends StatelessWidget {
  const _Fold({required this.open, required this.child});

  static const duration = Duration(milliseconds: 200);

  final bool open;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ExcludeFocus(
      excluding: !open,
      child: ExcludeSemantics(
        excluding: !open,
        child: ClipRect(
          child: AnimatedAlign(
            duration: duration,
            curve: Curves.easeInOut,
            alignment: Alignment.centerRight,
            widthFactor: open ? 1 : 0,
            heightFactor: 1,
            child: child,
          ),
        ),
      ),
    );
  }
}

/// 阅读器和全局的阅读设置共用
class AutoScrollSpeedSetting extends StatefulWidget {
  const AutoScrollSpeedSetting({super.key});

  @override
  State<AutoScrollSpeedSetting> createState() => _AutoScrollSpeedSettingState();
}

class _AutoScrollSpeedSettingState extends State<AutoScrollSpeedSetting> {
  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.speed),
      title: Text("自动滚动速度".tl),
      subtitle: SizedBox(
        height: 25,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              top: 0,
              bottom: 0,
              left: -20,
              right: 0,
              child: Slider(
                min: _kMinAutoScrollSpeed.toDouble(),
                max: _kMaxAutoScrollSpeed.toDouble(),
                divisions: (_kMaxAutoScrollSpeed - _kMinAutoScrollSpeed) ~/
                    _kAutoScrollSpeedStep,
                value: autoScrollSpeed.toDouble(),
                overlayColor: WidgetStateColor.resolveWith(
                    (states) => Colors.transparent),
                onChanged: (v) => setState(() => autoScrollSpeed = v.round()),
                // 拖动中不反复写入设置文件
                onChangeEnd: (_) => appdata.updateSettings(),
              ),
            )
          ],
        ),
      ),
      trailing: SizedBox(
        width: 56,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            "${autoScrollSpeed}px/s",
            style: const TextStyle(fontSize: 14),
          ),
        ),
      ),
    );
  }
}
