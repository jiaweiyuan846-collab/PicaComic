# 阅读器验收题对照表

只检验「应该是什么样」，聚焦两条核心规则：

1. **规则 1**：没真正显示、下完、合并完的，不能记成「看过」「下完」「已合并」「成功」。
2. **规则 2**：任何一步失败、中断或冲突，原来的漫画、备份、设置、登录都还在。

测试文件简称（括号内通过/失败数为**出题时修复前的历史记录**，不代表当前结果）：
- `RC` = `test/reader_chapters_test.dart`（已有，87 条）
- `PR` = `test/acceptance/reader_probes_test.dart`（13 个试验脚本转正，出题时 47 条：47 通过 / 0 失败）
- `RG` = `test/acceptance/reader_progress_rules_test.dart`（进度与已读规则矩阵，出题时 60 条：51 通过 / 9 失败）
- `IN` = `test/acceptance/reader_inputs_test.dart`（输入入口矩阵，出题时 26 条：25 通过 / 1 失败）
- `MS` = `test/acceptance/reader_media_series_test.dart`（收藏保存分享/合并系列/无章节，出题时 18 条：16 通过 / 2 失败）
- `AS` = `test/next/auto_scroll_test.dart`（第二批「匀速自动滚动」，9 条，出题时全部失败；其中一条题里的时间算错了，已改正，见第 3 节）
- `AT` = `test/acceptance/reader_auto_scroll_test.dart`（自动滚动的补充用例，47 条：全部通过）
- `NB` = `test/next/next_book_page_test.dart`（第二批「看完一本后的接着看页」，20 条：全部通过）
- `NT` = `test/acceptance/reader_next_book_test.dart`（接着看页的补充用例，29 条：全部通过）
- `NR` = `test/acceptance/next_book_review_test.dart`（接着看页预审，26 条：全部通过）
- `HS` = `test/acceptance/history_source_test.dart`（不同漫画源编号相同，16 条：修复前 11 条失败，修复后全部通过）

---

## 1. 入口 × 出错方式 × 六种模式对照表

六种阅读模式：`1` 左到右、`2` 右到左、`3` 上到下翻页、`4` 上到下连续、`5` 双页、`6` 双页反向（含 `implicitData[1]='1'` 首页单张）。每条涉及进度的用例均在退出后直连 SQLite `history.db` 复查 `ep/page/max_page/readEpisode`，并校验同章不重复请求。

| 入口（含代码补查入口） | 正常基线 | 图转圈 / 地址到图未到退出 | 图片加载失败 | 章节地址失败 / 断网恢复 | 极短章 / 末章 / 退出后旧请求 | 出题时状态 |
| --- | --- | --- | --- | --- | --- | --- |
| **从详情/历史打开（首开无记录）** | `RG`: `baseline: brand-new comic records read` (1/4/5) | `RG`: `rule1: brand-new comic with held image` (1~6) | `RG`: `rule1: brand-new comic whose first image fails` (1/4/5) | `RC`: `if the reader cannot show anything` | `RC`: `nothing is loaded after the reader was closed` | **FAIL（真问题 #1）** |
| **从详情/历史打开（已有记录）** | `RC`: `pages, history and images agree` (5/6 含首单); `history_test.dart`（损坏行恢复）；`HS`（编号相同的另一源漫画不共用、不改动） | `RC`: `when the comic is opened at another chapter` | `RG`: `rule2: reopening with existing history preserves DB` (1~6) | `RC`: `if the reader cannot show anything` | `RC`: `nothing is loaded after the reader was closed` | PASS |
| **滚动/翻页进下一章** | `RC`: `scrolling goes on` / `turning pages enters the next chapter` (1~3/5/6); `PR`: `audit2 paged matrix` (1~3/5/6) | `RC`: `until an image is shown after scrolling/turning` (1/4/5/6) | `RC`: `because chapter 1/2 failed are not read` | `RC`: `a failed chapter can be loaded again` / `a page waits`; `PR`: `matrix offline to online` (1~6) | `RC`: `short chapters` / `last chapter ends`; `PR`: `audit1 100 chapters` / `memory 30x15` / `edges preload` (1~6) | PASS |
| **回到上一章** | `RC`: `scrolling back shows the end`; `PR`: `audit3 single first spread backward` (5/6) | `RG`: `returning to previous chapter keeps current DB while prev images are held` (1~6) | 同左（`FakeImage.broken` 与 `held` 走同一 `_isShown` 门控） | `RG`: `returning to previous chapter with failed URL` (1~6); `PR`: `audit3 prev failure retry anchor` | `PR`: `audit3 late next after turning back` / `scrolling away while prev loads` | PASS |
| **章节列表里选章 (`EpsView`)** | `PR`: `audit2+timed slider drag/tap and EpsView reverse locate` | `RC`: `until the image of a chosen chapter is shown` (1/4/5) | `RC`: `while the image fails, then changed once` (1/4/5) | `RC`: `until a chosen chapter is shown` (1/4/5); `RG`: `refresh_() and re-selecting current chapter` | `RC`: `although a short chapter cannot reach the top` / `when another chapter is chosen before`; `PR`: `audit2 jump away during preload` | PASS |
| **上一章/下一章按钮（工具栏 & FAB）** | `RG`: `toolbar prev/next chapter buttons` (1/2/4/6); `PR`: `audit2 continuous autoNext=0 FAB` | `RG`: `toolbar prev/next` (held prev) / `next chapter button on last chapter` (held last) | 同左（走同一 `_openChapter` 门控） | `RG`: `toolbar prev/next` (broken next + retry) / `continuous FAB pull-up trigger` | `PR`: `audit2 continuous autoNext=0 FAB`（首章/末章/无章无 FAB） | PASS |
| **拖/点进度条 (`CustomSlider`)** | `PR`: `audit2+timed slider` / `negative slider on negative-index ch1`; `RG`: `reversed mode slider` (2/6) | `RG`: `slider jump onto held page` (1~6) | `RG`: `slider jump onto broken page` (1~6) | N/A（进度条只在当前已加载章节页码内跳转） | `RC`: `slider reaches the end of the last chapter`；单页章自动隐藏进度条 | PASS |
| **点屏幕翻页 (`TapController`)** | `IN`: `tap zones` (1~6) / `disabled`; `IN`: `reversed tap` (1~4) | `IN`: `tap onto held image` (1~6) | 同左（复用 `jumpToNextPage`/`_isShown`） | 走同 `jumpToNextPage` 失败门控（见键盘/翻页） | 工具栏打开时点非工具栏区域先收起工具栏 | **FAIL（真问题 #3：模式 4 忽略反转点按）** |
| **键盘翻页 (`KeyboardListener`)** | `IN`: `arrow keys turn pages` (1~6); `PR`: `audit4 fast key races` (1/2/3/5/6) | 复用 `jumpToNextPage` / `_isShown` | 复用 `jumpToNextPage` / `_isShown` | `IN`: `arrow keys ... respect failed next chapter` (1~6) | `PR`: `audit4 fast key races`（连按竞态不乱跳） | PASS |
| **音量键 (`ListenVolumeController`)** | `IN`: `volume controller wires up/down` / `stays null when settings[7]=0` | `IN`: `volume controller ... respects held images` | 同左（回调直连 `jumpToNextPage`/`jumpToLastPage`） | 复用 `jumpToNextPage` 失败门控 | `Platform.isAndroid/isIOS` 通道绑定仅移动端生效（Windows 宿主机不订阅 `EventChannel`） | PASS（通道层受平台限制未实测） |
| **自动翻页 (`autoPageTurning`)** | `RC`: `pages turn automatically` / `short chapters do not stop turning` | `RG`: `advancing over held images does not record unseen pages` (1/4/5) | 同左（复用 `_isShown`） | `RG`: `stops at failed next chapter without marking it read` (1/4/5) | `RG`: `stops when autoNext=0` / `exiting while auto page turning` | PASS |
| **中途开关「自动接下一章」** | `RC`: `settings change while reading`; `PR`: `matrix toggle autoNext at short chapter` (1~6) | 复用 `restartView` + `_isShown` | 复用 `restartView` + `_isShown` | `PR`: `matrix offline to online` (1~6) | `RC`: `follow when turned on at beginning / end` | PASS |
| **合并系列跨本 (`SeriesReadingData`)** | `RC`: `every comic of a series`; `PR`: `timed series resume forward & backward`; `MS`: `multi-chapter books` | `RC`: `but not placeholders` / `not the next one while loading`; `MS`: `rule1: brand-new series with held first book` | `MS`: `next book broken image` (1/4) | `MS`: `next book URL failure` (1/4) | `RC`: `when short ones are passed at once` / `passed one while next loading` | **FAIL（真问题 #1 延伸至首开系列）** |
| **退出再进** | 以上各格及 `RC`: `scrolling goes on` / `pages, history and images agree` | `RG`: 退出后延迟释放不回写；`RC`: `until image shown` | `RC`: `while image fails` | `RC`: `nothing is loaded after closed` | `PR`: `audit2 jump away during preload`; `RG`: `exiting while auto page turning` | PASS |
| **【补查】鼠标滚轮 (`PointerScrollEvent`)** | `IN`: `mouse wheel turns pages` (1) / `mouse wheel scrolls` (4) | `IN`: `mouse wheel ... preserves DB on held page` | 同左 | 复用 `jumpToNextPage` | 连续模式跨章落库 | PASS |
| **【补查】宽屏快捷翻页 & 关闭按钮** | `IN`: `wide-screen corner buttons turn pages and close button saves DB` | 复用 `jumpToNextPage` | 复用 `jumpToNextPage` | 复用 `jumpToNextPage` | 仅 `width > height && settings[4]=='1' && settings[0]=='0'` 生效 | PASS |
| **【补查】右键菜单 (`handleSecondaryTapUp`)** | `IN`: `right-click context menu opens chapters and exits cleanly` | 复用 `EpsView` / `App.globalBack()` | 复用 `EpsView` | 复用 `EpsView` | 菜单退出落库完整 | PASS |
| **【补查】阅读中切换阅读模式 & `refresh_()`** | `RC`: `settings change while reading` | `RG`: `switching reading mode when page 1 is held` / `refresh_()` | 同左 | `RG`: `refresh_() and re-selecting current chapter` | 切换模式重置到第 1 页且不覆盖未显示页的旧记录 | PASS |
| **【补查】错误页操作（重试/切换章节/返回）** | `RG`: `error view switch-chapter and back buttons` | 切换目标章后走 `_isShown` | 同左 | `RG`: `error view`（切正常章不标失败章已读，点返回保留旧进度） | 无章漫画点「切换章节」弹提示，不改进度 | PASS |
| **【补查】无章节漫画 (`hasEp == false`)** | `RC`: `a comic without chapters ends`; `PR`: `audit2 paged matrix` (1~3/5/6) | `MS`: `no-chapter comic saves seen page, ignores held page` (1~6) | 同左 | `requests == [1]`（不请求第 2 章） | 连续模式末页释放图片后需滚至底再记末页 | PASS |
| **【每格必查】收藏 / 保存 / 分享** | `RC`: `a collected image keeps its chapter and page`; `MS`: `favorite` (1~4) / `save and share` / `series multi-chapter` | `MS`: `rule1: selectImage must not offer a broken/unloaded image` | 同左 | `RC`: `there is no image to collect at a failed chapter` (1/3/6) | `PR`: `pick500`（超长图只选屏内章，不选屏外章） | **FAIL（真问题 #2）** |

---

## 2. 原 13 个试验脚本迁移对照

原件位置：`pica-probes/reader/`（只读未改动）。

| 原脚本 | 原脚本覆盖内容 | 正式测试位置 |
| --- | --- | --- |
| `audit1.dart` | 末位开关、1 页短章、选失败章、加载中退出、重复预加载、双页偶数恢复/长按/首单、100 章翻页 | 前 8 项已在 `RC` 覆盖；100 章翻页 → `PR`: `probe/audit1` |
| `audit2.dart` | 5 种分页模式 × 开关矩阵、连续关闭 FAB、开头开开关、预加载中跳走、进度条 + 章节列表倒序定位 | 开头开开关已在 `RC`；其余 4 项 → `PR`: `probe/audit2*` |
| `audit3.dart` | 双页滑块选图、首单倒翻、上一章失败重试锚点、预加载退出、回退后晚到下一章、失败页选图、短章自动翻页、上拉等上一章再下滚 | 滑块/失败选图/自动翻页已在 `RC`；其余 4 项 → `PR`: `probe/audit3*` |
| `audit4.dart` | 5 种分页模式快按键竞态、分页失败不重复请求、负下标章节滑块 | 失败不重复已在 `RC`；其余 2 项 → `PR`: `probe/audit4` & `probe/negative` |
| `drawer.dart` | 章节列表选快/慢/失败/中间单页章 | 已在 `RC` (`the position is kept` 组) 完整断言覆盖 |
| `edges.dart` | 延迟短章、提前滚过未加载章、6 模式 × 预加载 0/2/15、合并系列单屏/滚动 | 6 模式预加载上限 → `PR`: `probe/edges`；其余已在 `RC` |
| `matrix.dart` | 6 模式短章开关并来回翻、6 模式断网恢复不重试风暴 | 全部转正 → `PR`: `probe/matrix*` |
| `memory.dart` | 大量章节连续滚动缓存上限与回滚不重拉 | 全部转正（30×15） → `PR`: `probe/memory` |
| `negative.dart` | 负下标章节连续模式滑块定位 | 全部转正 → `PR`: `probe/negative` |
| `pending.dart` | 选慢末章、滚过占位符、系列滚进慢书后退出 | 已在 `RC` (`the position is kept` & `series` 组) 完整覆盖 |
| `pick500.dart` | 超长延迟图加载后点工具栏收藏只收屏内图 | 转正 → `PR`: `probe/pick500` |
| `repro.dart` | 占位符未加载、超长图仅首图可见、系列跳过短书 B | 已在 `RC` (`images which are not loaded` & `series` 组) 完整覆盖 |
| `timed.dart` | 错峰加载不抖动不飘锚点、120 章章节列表倒序定位、合并系列正反向续读 | 全部转正 → `PR`: `probe/timed*` & `probe/audit2+timed` |

---

## 3. 第二批「匀速自动滚动」约定与验收题

测试文件：`test/next/auto_scroll_test.dart`，补充用例在 `test/acceptance/reader_auto_scroll_test.dart`。实现在 `lib/pages/reader/auto_scroll.dart`。

### 给实现方的界面与设置约定

| 项目 | 约定值 | 说明 |
| --- | --- | --- |
| 工具栏按钮 Tooltip | `自动滚动` | 连续模式（`settings[9] == "4"`）底部工具栏的开关按钮，开启/停止匀速自动滚动 |
| 设置项标题 | `自动滚动速度` | `ReadingSettings`（及全局阅读设置）中连续模式下的 `ListTile` 标题，内含 `Slider` |
| 设置存储下标 | `appdata.settings[91]` | 接在 `[90]`（自动接续下一章）之后，存逻辑像素/秒字符串，默认 `"120"`（建议范围 `20`~`600`） |
| 速度显示单位 | `px/s` | `ListTile.trailing` 显示如 `120px/s` 或 `120 px/s` |
| 连续模式点屏翻页 | 滚动 `75% ~ 98%` 屏高 | 替换写死的 `600px`，推荐 `viewportHeight * 0.85`~`0.90`，保留少量上下文重叠 |

### 实现时补充的约定

- 开始后收起工具栏，右下角的小条显示速度，可以调慢、调快和停止。等图时显示「等待加载」，图或下一章失败时显示「重试」。
- 小条 3 秒没有操作就收成停止按钮，手指或鼠标在小条上时不收。收起时轻点屏幕只展开小条，不翻页也不开工具栏，展开后再点才照常。移动鼠标也会展开。等待加载和加载失败时没有加减按钮，也不收起。
- 工具栏、设置、章节列表或弹窗打开时原地等待，关掉后接着滚。按住超过 0.3 秒再松开不算点按，不会翻页或打开工具栏，也不触发长按缩放。
- 滚动时不显示换章的悬浮按钮，它和小条在同一个位置。停下 1 秒后照常出现，这 1 秒内点那个位置没有反应，连点停止不会换章或翻页。
- 手机上自动滚动和自动翻页时屏幕保持常亮，停下后恢复成「保持屏幕常亮」的设置。
- Windows 上只有自动滚动在往前走时不息屏也不睡眠，停止、滚到末尾、退出、切到后台或换下一本时立刻恢复。等图、打开弹窗等原地等待超过 10 秒也恢复，接着滚时重新保持。自动翻页和「保持屏幕常亮」在电脑上仍不起作用，macOS 和 Linux 没有处理。
- 停在章末等待下一章时，本章最后一页已完整显示，进度记到这一页。下一章出来后也留在这一页，直到它到达屏幕顶部。用户往回滚动或跳转后按实际位置记，转屏和图片改变大小不算往回。
- `滚动时退出` 一条仍失败：题里以 `300px/s` 滚 `1.5s`，约 `465px`，而第 1 页高 `700px`，到不了第 2 页。只有工具栏在开始后仍开着、边滚边等题目去关时才够得着，与「滚动中工具栏收起来」相反。同样的检查加长时间后在 `AT` 的 `leaving while it scrolls keeps the page of that moment` 中通过。

### 用例清单（8 通过 / 1 失败）

| 场景 | 用例名 (`test/next/auto_scroll_test.dart`) | 校验要点 |
| --- | --- | --- |
| 点屏滚将近一屏 | `tap screen in continuous mode scrolls nearly one viewport height` | 900px / 600px 两种屏高下，点下区滚动在 `75%~98%` 屏高内，点上区回顶 |
| 匀速滚动 + 接下一章 | `smooth auto-scroll advances steadily and chains into next chapter` | 帧间平滑推进（非跳步）、按 `px/s` 速度前进、跨进第 2 章、末章末页自动停并落库 `(0,0)` |
| 图没出来就滚到了 | `stops when scrolling reaches an unloaded image and keeps DB clean` | 遇转圈占位图必须停住不继续下滚，退出后数据库不记第 2 章已读 |
| 滚到加载失败图 | `stops when scrolling reaches a broken image and keeps DB clean` | 遇 `broken image` 必须停住，退出后数据库不记第 2 章已读 |
| 下一章加载失败 | `stops when next chapter fails to load and does not mark it read` | 滚到失败章节间隙必须停住，同章不重发，数据库保持第 1 章 |
| 切到后台 | `stops immediately when app goes to background` | `AppLifecycleState.paused` 后立刻停滚，后台期间零位移、零落库 |
| 按住暂停再松开 | `press-and-hold pauses auto-scroll and release resumes it` | 手指按住期间位移不变，松开后自动恢复滚动 |
| 中途改速度 | `changing speed mid-scroll alters scroll rate` | 滚动中在设置把 `自动滚动速度` 从 80 调到 320 `px/s`，新速率立即生效 |
| 滚动时退出 | `exiting while auto-scrolling leaves no error or late DB write` | 滚动中 `pop` 无异常、无残留 Ticker/Timer，退出后不改数据库且已看进度准确 |

---

## 3.5 第二批「看完一本后的接着看页」约定与验收题

测试文件：`test/next/next_book_page_test.dart`，补充用例在 `test/acceptance/reader_next_book_test.dart`。实现在 `lib/pages/reader/next_book.dart`（查找与打开）和 `lib/pages/reader/next_book_page.dart`（界面）。

### 给实现方的界面与设置约定

| 项目 | 约定值 | 说明 |
| --- | --- | --- |
| 设置项标题 | `看完后显示接着看页` | `ReadingSettings`（及全局阅读设置）中的 `ListTile` + `Switch` 开关 |
| 设置存储下标 | `appdata.settings[92]` | 接在 `[91]`（自动滚动速度）之后，默认 `"1"` 开启；`"0"` 关闭（关闭后保持现有末页提示与行为） |
| 小结页标识文字 | `接着看` | 末章末页再往后翻出现的小结页主标题/区块标题（与现有 `已读完` Toast 区分） |
| 推荐优先级与分组 | `同系列` → `同收藏夹` → `同作者` | 严禁推荐当前这本自己；跨来源重复项去重，只按最高优先级出现一次 |
| 无推荐 / 加载失败提示 | `没有找到下一本` / 含 `加载失败` | 无下一本或断网/查作者失败时页面照常打开，停止转圈，其它操作按钮保持可用 |
| 移动收藏按钮 | `移动收藏` | 点击后选择已有收藏夹；目标已有同一本时不重复、不丢；写入失败时保留原收藏夹记录 |
| 删除下载按钮 | `删除下载` | 未下载时不显示；点击后弹出确认弹窗（含 `取消` 和 `确认` 或 `删除`）；取消无变更；确认仅删当前这本，不影响历史与收藏；文件被占用删不掉时保留数据库记录并提示含 `失败` |
| 打开下一本与返回栈 | 替换当前阅读器路由 | 点击下一本前先落库当前已读完进度，下一本从其自身上次进度打开，返回时不叠出多层阅读器 |

实现时补充的约定（`NT` 覆盖）：

- 分页方式中接着看页是最后的过渡页。上下连续方式中列表停在末尾，继续上滑时页面从底部盖上来，拉出不足 15% 松手则收回，下滑收回后位置不变。快速滑动冲到末尾不会展开，末页图片还在加载时也不展开。
- 匀速自动滚动到末尾先停下，留 3～8 秒看完最后一屏再展开，期间触摸屏幕、滚动、跳转、自己展开或收起、转屏都会取消，状态栏和安全区变化不取消。不会自动打开下一本。
- 同系列先列后面的各卷，再列前面没看过的，同一卷的其它版本不算。同收藏夹从这本之后往下找，到末尾再回到开头，没看过的在前。
- 查作者只在页面打开后进行，用图源已有的搜索，20 秒超时，可以重试，不写入搜索历史，结果加在末尾。
- 最推荐的一本需要联网（没有下载，或接下来要看的那一章没有下载）、又有本机能打开的可推荐时，最后一页显示后先试着加载它，最多等 5 秒。没有登录的哔咔不会发出请求，换后面的一本来试，都不能用来试时按有网络处理。服务器没有任何回应视为没有网络，只列本机能打开的，点「重试」换一个漫画源再试，连上后其余的加在末尾。有回应但打不开（例如已下架）时顺序不变。列表显示后才断网的，位置不动，打开失败时弹出已下载的几本。
- 只下载了一部分章节的漫画，没有网络时：从没看过的从第一个已下载的章节打开；上次停在没有下载的章节的不推荐，以免改掉进度。
- 已知限制：自定义漫画源没有发出请求就报错（例如脚本自己检查登录）时，会当成没有网络，点「重试」会换另一个漫画源再试。
- 合并阅读时，移动收藏和删除下载只针对其中最后一本。
- 点「看下一本」时，看过而且停在最后一话最后一页的从头开始，看过之后又重看到一半的接着那里看，都仍算「看过」。
- 从已下载的信息面板打开，看的时候删掉了下载，面板随之关闭，不影响正在看的下一本。合并系列只删掉一部分时，面板只列剩下的。
- 「看过」只用于看到过最后一页的漫画，看过之后重看也不取消。阅读器把它记在 `history` 表的 `finished` 列。旧记录没有这一列，只在能确定时推断：无章节漫画停在最后一页，或已知章节数的多话漫画位置归零且末话已读。其它情况显示「看到第几页」，例如旧记录中的单话漫画，以及只收藏、不知道有几话的漫画。
- 上下连续方式中，末页比屏幕高时，看到它的底边才算看完。
- 不同漫画源的编号相同时，后看的一本当作没有记录：不显示「看过」和页码，从第 1 页打开，进度不保存，原来那条一点不变。每次打开阅读器提示一次和哪一本撞号，先在历史记录里删掉那本就能改记这一本。合并系列里只有撞号的那一册不记。两边的漫画源有一边认不出来时不算撞号（`HS` 覆盖）。

### 用例清单（20 条全部通过）

| 维度 | 用例覆盖 (`test/next/next_book_page_test.dart`) | 校验要点 |
| --- | --- | --- |
| 1. 什么时候出现 | 6 种模式 × 中间章不出现/末章末页后出现（6 条）、无章节/单页漫画、合并系列末本末页后、自动翻页与音量键停住 | 共 9 条 |
| 2. 没看到不算看过 | 末页图未加载翻过不记看完、只看推荐不写下一本历史、往回翻回到末页进度不变、小结页点收藏/保存/分享不导出别页 | 共 2 条 |
| 3. 选下一本 | `同系列 > 同收藏夹 > 同作者` 排序、不推自己、去重、保存当前进度并按下一本原进度 `(2,3)` 打开、返回不叠栈 | 共 1 条 |
| 4. 空态与断网失败 | 无下一本显示 `没有找到下一本` 不转圈；查作者失败显示 `加载失败` 不转圈且按钮可用 | 共 2 条 |
| 5. 移动收藏 | 正常移动到已有收藏夹、目标已有不重复不丢、SQLite 触发写失败时原收藏仍在 | 共 2 条 |
| 6. 删除下载 | 未下载不显示、取消不变、确认只删本本且保留历史收藏、文件占用删不掉时保留记录并提示失败 | 共 3 条（含 1 条未下载 + 1 条取消/确认 + 1 条文件占用） |
| 7. 设置开关 | 在 `ReadingSettings` 关闭 `看完后显示接着看页`（`settings[92]='0'`）后与现状一致 | 共 1 条 |

---

## 4. 出题时发现的真实问题（历史记录，修复前）

以下 3 项为最初出题时记录的失败情况（后续已修复，保留此节作对照）：

1. **[严重 · 违背规则 1] 首次打开无历史记录的漫画或合并系列时，图片尚未加载/加载失败就立即记已读并写进度**
   - 位置：`lib/pages/reader/reading_logic.dart:609-614`（`onChapterLoaded` 中 `if (_isFirstOpen && !_hasRecord)` 跳过图片加载直接 `markRead(order)` 并调用 `updateHistory()`）。
   - 重现：`RG` 中 `rule1: brand-new comic with held image`（6 种模式）、`rule1: brand-new comic whose first image fails`（模式 1/4/5）、`MS` 中 `rule1: brand-new series with held first book image`（共 10 条失败；同文件正常基线 `baseline: brand-new comic records read after image loads` 全通过）。
   - 影响：用户从详情页首次打开某章（甚至选第 2 话），章节地址到了但图片一直转圈或报错后退出，数据库却已记成「读到第 2 话第 1 页、第 2 话已读」；1 页短章甚至直接记成已读。
2. **[高 · 违背规则 1] 收藏/保存/分享的选图弹窗会把屏幕上加载失败/未加载的占位图当成有效图片列出**
   - 位置：`lib/pages/reader/reading_logic.dart:421-445`（`visibleImages` 未过滤 `ComicImageStatus.loading` / `ComicImageStatus.failed`）。
   - 重现：`MS` 中 `rule1: selectImage must not offer a broken/unloaded image on screen`（正常已加载图收藏/保存/分享基线均通过）。
   - 影响：屏幕上明明是报错重试界面或转圈占位，点击收藏/保存/分享仍把它列为「屏幕上的图片」并重新走下载流，可能保存/收藏失败或收藏到用户从未见过的图。
3. **[中 · 功能缺陷] 连续模式下「反转点按翻页」(`settings[70]=1`) 无效**
   - 位置：`lib/pages/reader/touch_control.dart:318-324`（`case "4":` 未调用 `updatePageWithSetting`，直接写死 `jumpToNextPage()`/`jumpToLastPage()`）。
   - 重现：`IN` 中 `reversed tap setting (settings[70]=1) flips zones in paged and continuous modes`（模式 1/2/3 通过，模式 4 失败）。
   - 影响：用户开启「反转点按翻页」后，在最常用的上下连续模式下点按方向不会反转。

---

## 5. 已知限制

- **单页跨章转场动画尚未落稳时的短暂选图窗口**（终审报告第 11 节）：在单页翻页模式（模式 1/2/3）跨章拖动/动画滑过一半、下一章第 1 页仍在转圈加载的短暂瞬间，`image_view.dart` 的 `loadingBuilder` 按当前章加图库序号登记状态，而 `visibleImages`/`shownImages` 按下一章下标查询，导致若此时触发收藏/保存/分享，候选列表可能短暂包含未加载完成的占位项。该现象仅在动画中途触发时复现，页面落稳后无此问题，当前作为低频已知限制保留，暂不修改。
- **已在线预载的章若后续下载版页数更多**：同一阅读会话内按该章打开时的页数继续阅读（已下载的对应页会直接读本机文件），多出的页在下次重新打开该章时自动按本机下载版显示。看到较短列表的末页时，只要本机这一章后面还有页，就不会记成看完，进度留在这一页。
