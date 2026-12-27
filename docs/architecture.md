# Pica Comic 架构导览

本文所有路径均以仓库根目录为准，工程规范、机器关命令与打包清单见 [AGENTS.md](../AGENTS.md)。排错时建议先确认 **图源 key、漫画原始 ID、下载 ID、章节编号与时钟表**，再沿对应模块链路定位——同一本漫画在不同存储层中的标识并不完全相同。

## 1. 进程启动、导航与全局状态

```text
main → init → MyApp → WelcomePage / AuthPage(pinned) / MainPage
init → 6 个内置源 + QuickJS 自定义源 → ComicSource.sources

探索 / 单源搜索 / 全源搜索(AllSearch) → 图源回调 → ComicTile → ComicPage
  ├─ 阅读 → ComicReadingPage → ReadingData / SeriesReadingData
  │    ├─ ChapterWindow（多章连续窗口）+ AutoScroll（连续匀速滚动）+ NextBookFinder（接着看）
  │    ├─ 已下载章节 → DownloadManager → 本地文件（缺页可回退网络）
  │    ├─ 未下载章节 → 图源网络请求 → ImageManager → CacheManager 磁盘缓存
  │    └─ 可选按需超分 → HdWindow / HdLibrary → windows_hd（局域网 DirectML）
  ├─ 下载与书库 → DownloadManager（downloading → _finishing → download.db）
  │    └─ 本地查重与回收站（lib/library/） / iOS 文件流式备份（ios_files_backup.dart）
  └─ 跨设备续看与备份 → HistoryManager / LocalFavoritesManager ↔ WebdavBackups（.picadata）
```

- **入口与窗口**（`lib/main.dart`）：先由 `runWebViewTitleBarWidget(args)` 处理独立桌面 WebView 标题栏进程。主流程在 `runZonedGuarded` 内初始化绑定、等待 `init()`、设置代理并启动 `MyApp`，桌面端再通过 `window_manager` 恢复窗口尺寸与位置。首路由取决于 `firstUse[3]` 与生物识别开关 `settings[13]`。
- **初始化顺序**（`lib/init.dart`）：`App.init()` 确定支持目录 `App.dataPath` 与缓存目录 `App.cachePath` → 配置日志文件（默认 `App.dataPath/log.txt`，Android 优先外部目录，iOS 置空，启动删除旧日志）→ `appdata.readData()` → 创建 `SingleInstanceCookieJar`、代理配置、缓存自动清理、Android Deep Link 与移动端 Workmanager → `checkDownloadPath()` 与 `_checkOldData()` → 串行等待 `JsEngine().init()` 与 `ComicSource.init()` → 并行初始化 `downloadManager`、`NhentaiNetwork`、`JmNetwork`、`LocalFavoritesManager`、`HistoryManager`、`AppTranslation` → 应用缓存大小上限。自定义下载恢复依赖已注册图源，调整 `JsEngine` / `ComicSource` 与 `downloadManager` 顺序会影响冷启动。
- **前后台生命周期与应用锁**（`lib/main.dart`、`lib/pages/auth_page.dart`、`lib/foundation/app_page_route.dart`）：切后台启用遮罩并在 `settings[13] == "1"` 时调用 `AuthPage.show()` 压入 `AppPageRoute(pinned: true)`；异步任务结束关闭自身页面或弹窗时不会把 `pinned` 的锁屏页误关掉，且锁屏状态下阻止侧栏交互。距上次同步超过 2 小时（`7200000ms`）恢复前台时触发 `Webdav.syncData()`。
- **导航与状态管理**（`lib/foundation/app.dart`、`lib/pages/main_page.dart`、`lib/foundation/state_controller.dart`）：`App.navigatorKey` 绑定根导航，`MainPageState` 绑定 `App.mainNavigatorKey` 并在启动延迟 `300ms` 后触发自动同步与剪贴板检查。`StateController` 维护进程内控制器表：`find<T>` 从末尾按类型与可选 tag 匹配，`findAll<T>` 供同步等跨页面协作（例如查询所有活跃的 `ComicReadingPageLogic` 与 `ComicPageLogic`）。

## 2. 内置与自定义图源注册机制

`lib/comic_source/comic_source.dart` 定义 `ComicSource`，经 `part` 组合分类、收藏和解析器。`ComicSource.builtIn` 持有 6 个 Dart 内置实例，`ComicSource.sources` 持有本次实际启用的全部源。`ComicSource.init()` 按 `lib/foundation/def.dart` 的 `builtInSources` 与 `appdata.settings[82]` 加载启用的内置源，再扫描 `App.dataPath/comic_source/*.js`。`ComicSource.reload()` 同时重置 Dart 与 JS 两侧注册表并重建。

| 注册 key | `lib/comic_source/built_in/` | 网络实现目录 | `ReadingData.downloadId` |
| --- | --- | --- | --- |
| `picacg` | `picacg.dart` | `lib/network/picacg_network/` | 原始 ID |
| `ehentai` | `ehentai.dart` | `lib/network/eh_network/` | `getGalleryId` 提取的画廊编号 |
| `jm` | `jm.dart` | `lib/network/jm_network/` | `"jm" + id` |
| `hitomi` | `hitomi.dart` | `lib/network/hitomi_network/` | `"hitomi" + id` |
| `htmanga` | `ht_manga.dart` | `lib/network/htmanga_network/` | `"Ht" + id`（注意 `HtReadingData.sourceKey` 为 `htManga`） |
| `nhentai` | `nhentai.dart` | `lib/network/nhentai_network/` | `"nhentai" + id` |

### 2.1 从搜索到详情页

1. **探索与搜索**：`lib/pages/explore_page.dart` 聚合 `explorePages`；单源搜索走 `lib/pages/search_result_page.dart`；多源并发选版搜索走 `lib/pages/all_search.dart`（各源独立 24 秒超时、结果分组对比，详情见 [doc/ios-search-library.md](../doc/ios-search-library.md)）。
2. **统一模型与错误返回**：列表模型见 `lib/network/base_comic.dart`；网络结果封装在 `lib/network/res.dart` 的 `Res<T>` 中，读取 `data` 前须先判 `error`。
3. **详情分派**：`lib/components/comic_tile.dart` 与 `lib/pages/comic_page.dart` 负责卡片与详情分派。六个内置源各自提供 `comicPageBuilder`，自定义源走通用 `_ComicPageImpl`（调用 `loadComicInfo` 得 `ComicInfoData`）。

### 2.2 QuickJS 自定义源生命周期

- `lib/pages/settings/comic_source_settings.dart` 通过 `ComicSourceParser.createAndParse` 写盘、解析并注册，失败则清理新文件；冷启动扫描单个失败仅记日志不阻断其他源。协议规范见 [doc/comic_source.md](../doc/comic_source.md)。
- `lib/foundation/js_engine.dart` 初始化 `FlutterQjs`、注入 `sendMessage` 桥并执行 `assets/init.js`，提供日志、数据读写、HTTP、HTML 解析、编解码、随机数与 Cookie 能力。JS 脚本具备完整网络与持久化读写权限，**只允许加载可信图源**。
- `lib/comic_source/parser.dart` 校验首行 `class ... extends ComicSource`，执行实例化后检查 `name`、`key`、`version`、可选 `minAppVersion` 及重名冲突，并将回调包装成 Dart 函数；读回 `<key>.data` 后延迟 `50ms` 调脚本 `init()`。

## 3. 请求、缓存、图片管线与局域网超分

- **网络与代理**：`lib/network/http_client.dart` 的 `setNetworkProxy` 配置全局 `HttpOverrides`，`lib/network/http_proxy.dart` 的 `HttpProxyServer` 受 `settings[58]` 控制（规则见 [doc/hosts.md](../doc/hosts.md)）。`lib/network/app_dio.dart` 的 `logDio` 装配 `MyLogInterceptor` 与 `AppHttpAdapter`；其中 `AppHttpAdapter.responses` 统计收到服务器响应的次数，供离线探活区分「真正断网」与「服务器已回应但业务报错」。JS 引擎另挂 `CookieManagerSql` 与 `CloudflareInterceptor`。
- **文本缓存**：`lib/network/cache_network.dart` 的 `CachedNetwork.get` 以 URL 为缓存键；通过 Zone 键 `CachedNetwork.skipCache: true` 可强制跳过缓存（用于网络探活等场景）。
- **图片加载与本地优先**：`lib/foundation/image_manager.dart` 的 `ImageManager` 返回 `Stream<DownloadProgress>`（JM 可触发 `startRecombineAndWriteImage`）。阅读器加载每页时，`ReadingData.loadImage` 会先实时检查 `_findLocalImage`（即使该章最初以在线方式打开，只要后来下载完成，断网时也能直接读到本地文件）；若已下载章节缺某页，`FileImageProvider` 会触发 `_loadOnlineFallbackBytes` 按需在线回退。
- **磁盘缓存防误删**：`lib/foundation/cache_manager.dart` 将索引写在 `App.dataPath/cache.db`、文件写在 `App.cachePath/cache/<0..99>/<md5>`。通过 `_writing` 集合追踪尚未写完的文件路径，保证并发清理 `checkCache` / `clear` 不会误删正在写入的缓存文件。
- **局域网超分（HD）**：`lib/hd/client.dart`、`lib/hd/library.dart`、`lib/hd/panel.dart` 与 `windows_hd/` 构成局域网配对式 2× 超分链路，支持整本离线替换/副本模式和阅读器内按需 `HdWindow`（当前页及后续两页预增强，切后台或翻页自动取消过期任务）。完整安全与配对协议见 [doc/lan-hd.md](../doc/lan-hd.md)。

## 4. 阅读器状态机

`lib/pages/reader/comic_reading_page.dart` 是 `pica_reader` 库入口，协同 13 个 `part` 文件管理六种阅读模式（`ReadingMethod`：`leftToRight`、`rightToLeft`、`topToBottom`、`topToBottomContinuously`、`twoPage`、`twoPageReversed`，双页首单开关存于 `appdata.implicitData[1]`）。进入阅读器时清空 `BaseImageProvider` 内存缓存并将上限提高至 `100 MiB`，退出时还原至 `50 MiB`（切换下一本 `replaced == true` 时保留给新阅读器）。

```text
进入阅读器 → loadEp(initialEp) → ChapterWindow.open
  │
  ├─ 图片渲染回报 → setImageStatus(viewId, idx, owner, status)
  │    └─ _isShown == true → _updateSeen() → 更新 seen & 经过章节 → _updateHistory() → history.db
  │
  ├─ 连续阅读(settings[90]=="1") → preloadNextChapter() → ChapterWindow.extend(prev/next)
  │    └─ 失败 → ChapterGap 显示错误与手动「重试」，不标已读
  │
  ├─ 匀速自动滚动(settings[91], 连续模式) → AutoScrollBar Ticker → _autoScroll(passed)
  │    └─ _screenStatus != loaded / 手指按住 / 遮挡 / 切后台 → 立即停滚
  │    └─ isFinished → stopAutoReading() → _openNextBookLater()
  │
  └─ 末章末页看完(settings[92]=="1") → NextBookView（分页）/ NextBookSheet（连续覆盖层）
       └─ NextBookFinder（同系列 → 同收藏夹 → 本机同作者 → 在线同作者 / 离线仅本地）
            └─ openNext() → replaced=true 交接至新 ComicReadingPage
```

### 4.1 严格展示门控与进度落盘

- **区分「目标位置」与「已看位置」**：`logic.order` / `logic.index` 仅表示当前定位；`logic.seen`（`SeenPosition`）只记录**实际已在屏幕上加载显示**（`_isShown`）的页。未显示任何图片就退出时，保留原有历史记录不变。
- **完读判定与页数差防护**：`history.db` 新增 `finished` 列（旧记录为 `null`，由 `History.isFinished` 兼容推断）。`ReadingData.isChapterEnd(seen)` 要求 `seen.isLast` 为真，并通过 `_hasLocalPagesAfter` 确认本地没有尚未展示的后续页。有章节漫画的首章首页和末章末页都存为 `(0, 0)`。首章首页本身不会置 `finished = true`，只有到达末章末页（`isEnd = readingData.isLastChapter(seen.order) && readingData.isChapterEnd(seen)` 为真）时才会置为 `true`。下次续看时，`ReadingData.start` 会对「已看完且停在末页」的漫画从 `(1, 0)` 重新打开。
- **跨源撞号保护**：`ReadingData._findHistory()` 传入 `historyType`，`ComicReadingPage._tellHistoryConflict()` 在进入阅读器时通过 `HistoryManager().findOther` 提示撞号，不覆写另一漫画源的进度。
- **合并系列阅读**（`SeriesReadingData` / `SeriesChapter`）：按标题解析（`SeriesTitle`）将多本本地单卷拼成虚拟章节列表，文件、历史与收藏仍归属各自单卷。`resolve(order)` 映射回单卷 `(ReadingData, ep)`；`_updateSeriesHistory` 逐卷保存历史并将同系列 `comicIds` 传入 `HistoryManager.saveReadHistory`，确保继续阅读时 `SeriesReadingData.resume` 能按最新时间回到最后阅读的卷与章；经过多本极短卷时，先前卷的时间戳减 `1ms` 保证晚于当前卷之前的顺序。

### 4.2 连续阅读窗口（`ChapterWindow`）

- 位于 `lib/pages/reader/reading_chapters.dart`。所有已加载章节按固定全局下标排列，两章之间隔一个 `ChapterGap` 索引；向前加载上一章使用**负数下标**，避免重排列表导致视口跳动。
- `load(order)` 对同章并发请求做去重（`_requests`）；`epoch` 在清空/关闭时递增，丢弃过期回调；`releaseImages` 在滚动时自动回收距当前页较远（默认保留前 10、后 30）的已解码图片以控内存。
- 章节加载失败记录在 `_errors[order]`，`ChapterGap` 展示失败信息与重试按钮，且不会触发自动重试死循环或误记已读。

### 4.3 匀速自动滚动（`AutoScroll` / `AutoScrollBar`）

- 位于 `lib/pages/reader/auto_scroll.dart`，仅在上到下连续模式下生效。由 `AutoScrollBar` 内部的 `Ticker` 驱动 `_autoScroll(passed)`，单帧步进时间上限 `100ms`，防止主线程卡顿导致一次跳过多屏。
- 停止/暂停守卫：`_screenStatus` 检查所有可见图片及即将到达的下一章分隔点，只要有图片仍在加载或失败即暂停滚动并展示「等待加载」或「重试」；弹窗遮挡（`_route?.isCurrent == false`）、工具栏展开、触屏按住（`TapController.fingers > 0`）、惯性滚动（`position.isScrollingNotifier.value`）或应用生命周期切入 `hidden`/`paused`/`detached` 时均自动暂停或停止。
- 亮屏保活：Windows 平台在自动滚动期间经 `lib/tools/keep_screen_on.dart` 的 `setWindowsDisplayRequired` 调用 `kernel32.dll` 的 `SetThreadExecutionState`，停止后还原。

### 4.4 看完后的「接着看」页（`NextBookFinder` / `NextBookView` / `NextBookSheet`）

- 当末页显示（`hasSeenEnd`）且 `settings[92] == "1"` 时，后台提前调用 `nextBook.loadLocal()` 准备推荐；真正打开页面时才由 `start()` 发起在线同作者搜索。
- 分页模式将其作为末章之后的过渡页（`NextBookView`），连续模式通过底部上拉手势或自动滚动结束后延迟触发的 `NextBookSheet` 覆盖在末页之上，保持列表原位；下滑或向上滚轮即可退回末页。
- `NextBookFinder._canConnect` 挑选可探测源（排除未登录哔咔或已卸载自定义源），在 `CachedNetwork.skipCache: true` 的 Zone 内限时 5 秒探测连通性；离线时进入 `isOffline` 模式，仅显示可离线打开的已下载漫画（`NextBook.opensOffline`），并记录 `_hidden` 供恢复联网后重试。
- 页面内置就地整理能力：移动本地收藏夹（`_MoveFavoriteSheet`）与删除当前本下载（受 `DownloadManager().isQueued` 保护，保留阅读记录与收藏）。

### 4.5 编号约定速查

| 场景 | 编号约定 |
| --- | --- |
| 章节 | 阅读器 `order` 从 1 开始；`DownloadedItem.downloadedEps` 存 0 基下标；`checkEpDownloaded(ep)` 查 `ep - 1`；无章节漫画读图传 `ep = 0` |
| 页码 | 展示页码与 `SeenPosition.page` 从 1 开始；图片 URL 列表与本地文件下标从 0 开始；分页模式存在跳章/接着看占位页；双页换算见 `ReadingMethod.galleryPageOf` |
| 自定义源 | 章节 ID 按 `eps.keys` 顺序索引；无章节自定义源在线读图须同步核对 `CustomReadingData.buildImageKey` |

## 5. 下载队列、离线书库与导入导出队列

核心实现位于 `lib/network/download.dart`（`DownloadManager`）与 `lib/network/download_model.dart`（`DownloadingItem`、`DownloadedItem`、`FolderWork`）。

```text
选章入队 → AddDownloadExt → downloading 队尾 → _saveInfo → newDownload.json(.tmp 原子改名)
                                  ↓ 空闲时启动队首
  start → getLinks → downloadCover(isUsableImage) → _scheduleTasks(并发 settings[79])
                                  ↓ 每页 .part + isUsableImage 校验后落盘    ↘ 退避重试(4/8/16/32s) → _onError
  _onFinish → 移出 downloading 放入 _finishing → 写入 finishingAt 到 newDownload.json
            → FolderWork 串行 _record() → 写入 download.db → 移出 _finishing → 启动下一项
```

1. **目录与队列持久化**：默认下载路径 `App.dataPath/download`，可由 `settings[22]` 覆盖（iOS 容器路径变更时自动回退支持目录；Android 创建 `.nomedia`）。`newDownload.json` 写入经 `_writeInfo` 串行排队并先写 `newDownload.json.tmp` 再原子改名；`_getInfo` 按条目容错，单个损坏任务或已移除的自定义源不会拖垮其余队列。
2. **完成入库两步空档防护（`_finishing` + `finishingAt`）**：任务全部页面下载完毕后，`_onFinish` 将其从 `downloading` 移到 `_finishing`，经 `FolderWork.add` 串行执行 `_record`：先写入带 `finishingAt` 时间戳的队列文件（最多重试 3 次），确认落盘后再把记录写入 `download.db`，随后才移除 `_finishing` 并启动队首下一项。此期间导出（`copyIndex`）与队列保存均同时包含 `_finishing` 和 `downloading`；若写库失败，任务回退到 `downloading` 队首并报错；冷启动时 `_isRecorded` 只清理已带 `finishingAt` 且库内时间戳 `>= finishingAt` 的项。
3. **文件命名与完整度校验**：`lib/tools/page_files.dart` 的 `pageNumber` / `pageFiles` 统一识别页文件并忽略封面与临时文件；`lib/tools/image_check.dart` 的 `isUsableImage`（`isWholeImage` 校验 JPEG/PNG/GIF/WebP/AVIF/HEIC/BMP/TIFF 尾标或结构，未知格式回退主线程 `canDecode`）拦截截断图。`lib/tools/io_tools.dart` 的 `_isUnfinished` 统一排除 `.<ep>-<page>.part`、`cover.jpg.tmp`、`newDownload.json.tmp`、`temp.zip*`、`.archive`、`.pica-hd-work` 与 `.pica-del-*`。
4. **换目录与整库替换**：
   - `updatePath` 在下载、入库或切换进行中直接拒绝，并禁止与 `App.dataPath` 重叠；迁移通过 `copyDirectory` 逐字节校验并打开目标 `download.db` 验证后才由 `appdata.saveDownloadPath` 原子改写 `settings`，任何失败自动回滚并保留无法确认的外部文件（`CopyLeftovers` / `OriginalsLostException`）。
   - 手动导入包含下载库时，`DownloadManager.checkLibrary` 在独立 `Isolate.run` 中全量核验数据库 `PRAGMA quick_check(1)`、每本目录与图片完整性：数据库或索引不可用抛 `UnusableLibrary`；仅部分漫画缺页/坏图抛 `IncompleteLibrary`，可经用户确认跳过残缺本并保留本机原有版本，其余交由 `replaceLibrary` 原子切换与可回滚清理。
5. **导出队列与旧备份保护**：`exportComic` / `exportComics` / `exportDataToFile` 在独立 `Isolate.run` 中由 `_CheckedZip` 打包并在关闭后调用 `zipEntries`（`lib/tools/zip_check.dart`）核验条目数与文件大小；落盘优先写入同目录 `.part` 再原子改名，目录不可写时回退 `_writeInPlace` 先备份旧文件到 staging，覆写失败还原旧文件或保全到 `App.dataPath/<name>.bak`（`_OldBackupMoved`）。
6. **特殊下载与书库扩展**：
   - 收藏批量下载走 `lib/network/favorite_download.dart`（`FavoriteDownloading`）；EH 归档模式走 `lib/network/eh_network/eh_download_model.dart` + `lib/network/file_downloader.dart` + `zip_check.dart`。
   - 本地书库指纹查重、系列分组与可逆回收站位于 `lib/library/`（`fingerprint.dart`、`scan.dart`、`recycle.dart`、`series.dart`），详情见 [doc/ios-search-library.md](../doc/ios-search-library.md)。
   - iOS 独立文件共享与流式备份位于 `lib/tools/ios_files_backup.dart`（Documents 下 `PicaComic_Backup`，使用 `pica_metadata.json` 与 `.pica_part` 临时文件，独立于 WebDAV）。

## 6. 跨设备续看与 WebDAV 同步数据流

### 6.1 本地数据分布与存储边界

以下相对路径以 `App.dataPath` 为基准（下载目录见第 5 节）：

| 文件 / 目录 | 实现与关键边界 |
| --- | --- |
| `settings` 与 SharedPreferences | `lib/base.dart` 维护字符串数组 `settings`（当前 `[0..92]`）、`firstUse`、`blockingKeyword`、`favoriteTags`、`searchHistory` 与不同步的 `implicitData`。`readDataFromJson` 始终保留本机下载目录 `[22]` 与认证开关 `[13]`；自动同步额外保留本机 WebDAV 配置 `[45]` |
| `comic_source/` 与 `cookies.db` | 自定义源脚本及 `<key>.data`（可能含账号/令牌）；`lib/network/cookie_jar.dart` 维护 SQLite Cookie 并在导入前用 `CookieJarSql.check` 验完整性 |
| `history.db` | 含 5 张核心表：`history`（主键单列 `target`，含 `max_page`、`finished`）、`image_favorites`（联合主键 `(id, ep, page)`）、`read_clock`（`target -> tick`，仅记录真正显示过的阅读位置）、`read_removed`（`(target, type) -> tick`，经触发器 `remove_read_clock` 写入并保留 7 天）、`favorite_clock`（`(folder, target, type) -> (tick, deleted)`，放在 `history.db` 中兼容把 `local_favorite.db` 全表当收藏夹的旧版本） |
| `local_favorite.db` | 每个收藏夹一张表，主键 `(target, type)`，辅表 `folder_order`、`folder_sync`，封面缓存在 `favoritesCover/`。所有增删改移动均经 `_change` 附加 `history.db` 在同一事务中更新 `favorite_clock`；批量写用 `addComics` / `createFolderWith`（全成或全滚），按钮入口用 `tryAddComics` 反馈错误 |
| `webdav_sync.json` | 仅存本机（`SyncState`），记录当前远端地址 SHA-256 `location`、`seen`、`deferred`、`own`、`parts`、`pending` 与服务端时钟偏差 `clockOffset`，采用 `.tmp` 原子替换 |

> **类型编号不可混用**：例如 `HistoryType.nhentai` 为 `5`，`FavoriteType.nhentai` 为 `6`，`ComicType` 还包含 `htFavorite`；自定义源 `intKey` 取 `key.hashCode`，反查依赖已加载图源。

### 6.2 跨设备逻辑时钟与合并规则

1. **服务端时钟校准**：每次 WebDAV HTTP 响应都会经拦截器调用 `SyncState.readClock(response.headers.value('date'))`，偏差在 2 分钟至 2 天之间时更新 `clockOffset`，使设备时钟不准的多端对齐到同一服务端时间轴。
2. **单条目单调时钟**：`saveReadHistory` 先取 `last = max(_lastTick(history.target, history.type, series), _readTime(latest))`，再取 `tick = max(Webdav.now(time), last + 1)`。`_lastTick` 汇总本条目的 `read_clock`、不撞号的 `read_removed` 及合并阅读时同系列其他卷的有效时间。`_readTime(latest)` 取库中当前记录的有效阅读时间，兼容没有 `read_clock` 的旧记录。记录不存在、仅打开详情未阅读或时间无效时返回 `0`。收藏变动同理通过 `FavoriteClock._next` 按单条 `(foldedFolder, target, type)` 单调递增。
3. **历史合并（`HistoryManager.mergeBackup` / `_mergeRow`）**：
   - `readEpisode` 始终取并集；任一设备 `finished == 1` 即置为已完成；显式 `finished == 0` 在合入较新位置时保留，避免旧推断误判已看完。
   - 若远端记录无时钟（旧版导出），绝不覆盖本机已有阅读进度；时钟相同时按 `(ep, page)` 确定性决胜。
   - 正在阅读器中打开且已显示过的漫画（`reading` 集合），若远端位置更新但本机仍在屏幕上阅读，则保住本机当前屏幕位置并将时钟推进到 `max(Webdav.now(), tick + 1)`。
4. **收藏合并与删除传播（`LocalFavoritesManager.mergeBackup`）**：
   - 与 `HistoryManager.mergeBackup` 通过 SQLite `ATTACH DATABASE` 在**同一个 `BEGIN IMMEDIATE` 事务**内提交或回滚。
   - 收藏夹名按 ASCII 大小写折叠（`_foldName`）对齐，保留本机既有大小写。
   - 常规同步尊重较新的 `deleted = 1` 墓碑并删除对应条目（超过 `FavoriteClock.maxDeleted = 20000` 条后按最旧淘汰）；`restore` 允许把本机已删的云端条目恢复并赋予新时钟；`manual` 仅增不删。

### 6.3 WebDAV 拉取、校验、导入与发布状态机

```text
Webdav.syncData / uploadData / downloadData
  └─ Webdav.exclusive（全局串行，与手动 importData / clearAppdata 互斥）
       ├─ pull()：readDir → 按版本号降序 candidates
       │    ├─ 跳过已知(_isKnown) / 已被新包 merged 覆盖 / 首次同步超过 24h 的 deferred 旧包
       │    ├─ 下载到缓存并校验 Content-Length → importBackup()
       │    │    ├─ Isolate.run(extractZip) + zip_check 防路径穿越与非法名
       │    │    ├─ 先全量校验 appdata / history.db / local_favorite.db / cookies.db
       │    │    ├─ 区分 isDeviceError（本机故障中止）与 FormatException（包损坏记 _damaged 并降级旧包）
       │    │    ├─ 活跃阅读器保护：保留 settings[9]/[90]/[92]（滚动中含 [91]）
       │    │    ├─ 快照 appdata / comic_source / cookies → 单事务合并双库 → 失败全量回滚
       │    │    └─ 内部回滚再失败 → 保护原件到 App.dataPath/import_recovery
       │    └─ 全成功记录 seen；若有 lostUpload 置 pending=true
       └─ publish()（仅上传路径）：
            ├─ version = max(now, last + 1) → exportDataToFile(includeDownload: false, merged: seen∪own)
            ├─ 上传 upload-<ver>-<rand>.part → 有大小信息时核对大小，仅缺失时回读 _compare
            ├─ MOVE 为 <ver>.picadata（409 不重试）→ _find 检查正式包 → 必须回读 _compare
            ├─ 比对通过后记录 own、从 parts 移除本次临时文件名 → _prune 清理旧包与残留临时文件
            │    ├─ 本机当日旧包须与 own 身份匹配，且有 mTime 或非空 ETag（有 mTime 时可无 ETag）
            │    └─ 仅当 ETag 以双引号（"）开头时，DELETE 才附带 If-Match
            └─ 若远端发现并发上传的 foreign 新包 → 触发一次补合并上传
```

## 7. 平台边界

| 平台 | 原生入口与 Dart 通道 |
| --- | --- |
| **Android** | `android/app/src/main/kotlin/com/github/pacalini/pica_comic/MainActivity.kt` 处理音量键、防截屏、系统代理、屏幕常亮与系统设置，对照 `lib/tools/key_down_event.dart`、`block_screenshot.dart`、`keep_screen_on.dart`、`lib/network/http_client.dart`。`lib/tools/background_service.dart` 的 Workmanager 仅用于哔咔打卡，漫画下载在进程内执行 |
| **iOS** | `ios/Runner/AppDelegate.swift` 注册通知、代理、常亮与音量通道（`VolumeStreamHandler` 目前仅维护接收器，未发真实音量事件）。`ios/Runner/Info.plist` 开启文件共享与就地打开，配合 `lib/tools/ios_files_backup.dart` 做 Documents 目录流式备份 |
| **Windows** | `windows/runner/main.cpp` 创建 Win32 宿主并透传参数。`lib/main.dart` 指定字体族 `font`（传统脚本 `windows/build_windows.py` 会注入 `fonts/NotoSansSC-Regular.ttf`）。自动滚动常亮由 `lib/tools/keep_screen_on.dart` 通过 `dart:ffi` 调用 `kernel32.dll` 的 `SetThreadExecutionState` |
| **macOS** | `macos/Runner/MainFlutterWindow.swift` 注册插件并调用 `hiddenWindowAtLaunch`，窗口显示与恢复由 Dart 侧 `window_manager` 控制 |
| **Linux** | `linux/my_application.cc` 创建 GTK 宿主并注册插件，依赖 `gtk3` 与 `webkit2gtk-4.1` |

跨端 WebView 位于 `lib/pages/webview.dart`：移动端与 macOS 使用 `flutter_inappwebview`（`AppWebview`），Windows / Linux 使用 `desktop_webview_window`（`DesktopWebview`）。排查登录态与 Cloudflare 过盾时须分别核对两端 Cookie 回传与窗口生命周期。

## 8. 构建、CI 与已知风险边界

### 8.1 自动化构建与检查流水线

| 配置入口 | 触发方式 | 环境与主要步骤 |
| --- | --- | --- |
| `.github/workflows/test.yml` | 推送 `jiaweiyuan846-collab/**` 或手动 | `windows-2022` + 固定 Flutter `3.50.3`（校验 commit）。`Check` 作业运行 `get_packages.ps1` → `build_zip_library.ps1` → `check.ps1 -Jobs 4`；`Windows_App` 作业编译 Release、配置出站防火墙断网并跑 `smoke_windows.ps1` |
| `codemagic.yaml` · `ios-unsigned` | 手动（Codemagic 控制台） | `mac_mini_m2` + 固定 Flutter `3.50.3` + Xcode `16.4` + CocoaPods `default`，编译无签名 `Runner.app` 并打包 `build/ios/iphoneos/app-ios.ipa` |
| `.github/workflows/main.yml` · `Build_IOS` | 手动 `workflow_dispatch` | `macos-26` + Flutter `stable` `arm64`（优先 Xcode 16.4），分析 `lib/tools/ios_files_backup.dart` 后构建并打包未签名 `app-ios.ipa` |
| `.github/workflows/main.yml` · `Build_MacOS` | 手动且 `build_macos=true` | `macos-15-intel` + Flutter `stable` `x64`（优先 Xcode 16.4），构建并上传 `pica_comic.app` |
| `.github/workflows/ios_simulator.yml` | 手动 `workflow_dispatch` | `macos-15` + Xcode 16.4，构建无签名 iOS 模拟器包（注意使用了较旧的 `actions/upload-artifact@v3` 与 runner 绝对路径） |
| `.github/workflows/linux.yml` | 手动 `workflow_dispatch` | `ubuntu-latest` 安装 Ninja/GTK/WebKit，运行 `debian/build.py` 与 `flutter_to_arch` 产出 `.deb` 与 Arch 包 |
| `.github/workflows/delete_old_workflows.yml` | 手动 `workflow_dispatch` | 清理旧 Actions 运行记录（默认保留 30 天、每工作流至少 6 次） |

本地 Windows 便携版构建请使用 `tool/build_windows.ps1 -Flutter <flutter.bat> -OutDir build/packages`（详见 [AGENTS.md](../AGENTS.md)）。现有 CI 仅产出未签名包或构建产物，不含自动打标签与发布 GitHub Release；应用内更新检测（`lib/network/update.dart`）通过对比 `Pacalini/PicaComic` 最新 Release 与 `lib/foundation/def.dart` 的 `appVersion` 完成。

### 8.2 已知风险与架构边界

- **`history.db` 单列主键限制**：出于兼容旧版数据库考虑，`history` 表仍以 `target` 单列为主键。跨源相同 ID 时采用「保护原条目、后开条目不落盘并弹窗提示」策略，无法同时为两个不同图源的同 ID 作品各自保存进度。
- **自定义源在线与下载行为差异**：在线阅读 `ImageManager.getCustomImage` 支持脚本覆写方法/请求体及 `onResponse` 字节校验；`lib/network/custom_download_model.dart` 的 `CustomDownloadingItem._getImage` 仅提取 URL 与请求头交给普通 `getImage`。遇到「在线正常但下载失败」的自定义源优先对照这两条路径。
- **旧版客户端混用同步**：旧版客户端不写 `read_clock` 与 `favorite_clock`，其上传快照不含逻辑时钟且可能删除新设备备份；新版通过 `SyncState.outdated` 一次性重查与 `lostUpload` 补传机制尽量保护数据，但旧版端仍无法感知新版删除墓碑。
- **压缩库测试隔离限制**：`zip_flutter` 原生库在 Flutter 测试主 isolate 中直接解压可能触发进程随机崩溃，所有解压测试与业务导入均须置于独立 `Isolate.run` 中执行。
- **真机与外部依赖盲区**：未签名 iOS 包需自行签名；真机滚动与触控手感、真实 WebDAV 服务端方言（如 ETag / MOVE / Content-Length 差异）、真实图源站防爬变化与长时阅读内存表现无法完全由离线单测覆盖，发版前需真机验证。
