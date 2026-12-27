# Pica Comic 架构导览

本文路径以仓库根目录为准。构建速查见 [AGENTS.md](../AGENTS.md)。排错时先确认图源 key、漫画原始 ID、下载 ID 和章节编号，再沿下图定位。相同漫画在不同层的标识可能不同。

## 1. 进程与页面

```text
main → init → MyApp → WelcomePage / AuthPage / MainPage
init → Dart 内置源 + QuickJS 脚本 → ComicSource.sources

探索 / 分类 / 搜索 → 图源回调 → 列表卡片 → ComicPage
  ├─ 阅读 → ComicReadingPage → ReadingData
  │    ├─ 已下载章节 → DownloadManager → 本地文件
  │    └─ 其他章节 → 图源网络请求 → ImageManager → 磁盘缓存
  └─ 下载 → DownloadManager → 各源下载模型 → 本地文件 + 完成索引
```

- `lib/main.dart` 先让 `runWebViewTitleBarWidget(args)` 处理独立标题栏入口。主路径在 `runZonedGuarded` 内初始化 Flutter、等待 `init()`、设置网络代理、运行 `MyApp`，桌面随后用 `window_manager` 配置窗口。`MaterialApp` 使用 Material 3，首路由取决于 `firstUse[3]` 与认证开关 `settings[13]`。
- `lib/init.dart` 先经 `App.init` 取得应用支持目录和缓存目录，读 `appdata`，建立 `SingleInstanceCookieJar`，配置代理、移动端后台任务及 Android 链接监听。检查下载路径和旧数据后，依次等待 `JsEngine().init()` 和 `ComicSource.init()`。随后 `Future.wait` 并行初始化下载、NH、JM、收藏、历史与翻译，最后设置缓存限制。自定义下载恢复时会按 key 强制查找图源，调整顺序会影响冷启动。
- `init` 的外层异常会记入 `LogManager`，入口仍可继续进入 UI。若多个模块同时失效，先查 `Init`、`JS Engine`、`ComicSource` 的早期错误。默认日志为 `App.dataPath/log.txt`，Android 有外部目录时改用该目录，iOS 将文件目标置空。启动会删除旧日志文件。
- `lib/foundation/app.dart` 的 `App.navigatorKey` 绑定根导航。`lib/pages/main_page.dart` 的 `MainPageState` 设置 `App.mainNavigatorKey`，处理登录、更新、续传提示和延迟同步。路由弹错层时核对使用的 context，尤其是侧栏和弹窗。
- `lib/foundation/state_controller.dart` 维护进程内控制器列表。`put` 默认不自动移除，`find<T>` 从末尾按类型及可选 tag 查找。`StateBuilder` 用 `init` 注册时启用自动移除，并按 id 订阅 `update`。同类页面叠放时检查 tag、销毁和异步回调，避免更新到后打开的页面。

## 2. 图源如何接入页面

`lib/comic_source/comic_source.dart` 定义 `ComicSource`，分类、收藏和解析器通过 `part` 组成同一库。`builtIn` 保存六个 Dart 实例，`sources` 保存本次加载的源。`init` 按 `lib/foundation/def.dart` 的 `builtInSources` 和 `lib/base.dart` 的 `isComicSourceEnabled` 读取 `settings[82]` 对应位，依次加载启用的内置源数据，再扫描 `App.dataPath/comic_source` 下的 `.js`。`reload` 清空 Dart 与 JS 两侧注册表后重建。

| 注册 key | `lib/comic_source/built_in/` 下的文件 | 网络目录 | `ReadingData.downloadId` |
| --- | --- | --- | --- |
| `picacg` | `picacg.dart` | `lib/network/picacg_network/` | 原 ID |
| `ehentai` | `ehentai.dart` | `lib/network/eh_network/` | `getGalleryId` 提取的画廊编号 |
| `jm` | `jm.dart` | `lib/network/jm_network/` | `jm` + ID |
| `hitomi` | `hitomi.dart` | `lib/network/hitomi_network/` | `hitomi` + ID |
| `htmanga` | `ht_manga.dart` | `lib/network/htmanga_network/` | `Ht` + ID，`HtReadingData.sourceKey` 写作 `htManga` |
| `nhentai` | `nhentai.dart` | `lib/network/nhentai_network/` | `nhentai` + ID |

### 从搜索到详情

1. `lib/pages/explore_page.dart` 汇总 `explorePages`，支持分区、分页和混排。`lib/pages/search_result_page.dart` 选取提供 `searchPageData` 的源，允许覆盖搜索结果构建器，通用列表调用 `loadPage`。
2. 列表模型见 `lib/network/base_comic.dart`。`lib/network/res.dart` 的 `Res<T>` 以 `errorMessage` 表示错误，读 `data` 前应检查 `error`，空数据会抛异常。`ComicListBuilder` 约定 `subData` 是最大页数或空值。
3. `lib/components/comic_tile.dart` 与 `lib/pages/comic_page.dart` 是卡片和详情分派点。六个内置源提供 `comicPageBuilder`。例如哔咔的 `searchPageData.loadPage` 调 `PicacgNetwork().search`，`PicacgComicPage.loadData` 调 `network.getComicInfo`，`read` 先经 `History.createIfNull` 再进入阅读器。对应 `lib/pages/picacg/comic_page.dart` 与 `lib/network/picacg_network/methods.dart`。
4. 自定义源走 `_ComicPageImpl`，调用 `loadComicInfo` 得 `ComicInfoData`，章节选择交给阅读器或 `addCustomDownload`。排查某个内置源的详情时先看它自己的页面，通用实现可能没有执行。

### 脚本生命周期

`lib/pages/settings/comic_source_settings.dart` 调 `ComicSourceParser.createAndParse` 写文件、解析并加入列表，解析抛错时删除新文件。启动扫描则记录单个失败并继续。扩展协议参考 [doc/comic_source.md](../doc/comic_source.md)，运行时以以下两端为准。

- `lib/foundation/js_engine.dart` 创建 `FlutterQjs`，注入 `sendMessage` 并执行 `assets/init.js`。Dart 接收日志、源数据读写、HTTP、HTML、转换、随机数和 Cookie 请求。脚本可访问网络和持久化数据，只加载可信代码。
- `lib/comic_source/parser.dart` 要求首个非空行以 `class ` 开始并含 `extends ComicSource`。先执行并实例化，再检查 `name`、`key`、`version`、可选 `minAppVersion` 和重复 key。校验允许字母、数字、下划线，生成代码使用点访问，建议用字母或下划线开头。元数据检查发生在执行之后。
- 解析器把 `search.load`、`comic.loadInfo`、`comic.loadEp`、`comic.onImageLoad` 等包装成 Dart 回调，读回 `<key>.data` 后延迟 50 ms 调用脚本 `init()`。注册完成时脚本初始化可能仍在等待。修改协议要同时验证导入、重载和下次冷启动。

## 3. 请求、缓存和图片

`lib/network/http_client.dart` 的 `setNetworkProxy` 设置 `HttpOverrides`，`lib/network/http_proxy.dart` 的 `HttpProxyServer` 受 `settings[58]` 控制，配置见 [doc/hosts.md](../doc/hosts.md)。`lib/network/app_dio.dart` 的 `logDio` 组合 `MyLogInterceptor` 和 `AppHttpAdapter`，后者可用 HTTP/2 或 IO 适配器。JS 引擎另挂 `CookieManagerSql` 和 `CloudflareInterceptor`。各调用点可自行创建 Dio，定位请求问题要看具体实例。

- `lib/network/cache_network.dart` 的 `CachedNetwork.get` 可选 Cookie 和缓存。缓存键采用 URL，命中直接返回本地文本与状态码 200。请求头和账号没有参与该键，切换账号时应检查缓存影响。
- `lib/foundation/image_manager.dart` 的 `ImageManager` 返回 `Stream<DownloadProgress>`。普通图走 `getImage`，EH、Hitomi、JM 有专门入口，JM 可触发 `startRecombineAndWriteImage`。`lib/foundation/image_loader/cached_image.dart` 的 `CachedImageProvider` 可走 `getCustomThumbnail`，封面和正文要分别验证。
- `lib/foundation/cache_manager.dart` 的 `CacheManager` 将索引写在 `App.dataPath/cache.db`，文件写在 `App.cachePath/cache`。`findCache` 检查记录与文件存在性，过期清理在 `checkCache` 中处理。读图内存缓存、可清理的磁盘缓存和正式下载目录各有生命周期。
- **自定义源在线正常、下载异常** 时，对比 `getCustomImage` 与 `lib/network/custom_download_model.dart` 的 `CustomDownloadingItem._getImage`。前者可覆盖 URL、方法、请求体和请求头，还会执行 `onResponse` 并校验返回的字节类型。后者提取 URL 和请求头交给普通 `getImage`。两条路径对脚本配置的支持有差异。

## 4. 下载队列与离线文件

核心在 `lib/network/download.dart` 和 `lib/network/download_model.dart`。`DownloadManager` 是实现 `Listenable` 的单例，持有队列与完成索引。`DownloadingItem` 表示进行中的工作，`DownloadedItem` 表示已入库的漫画。

```text
详情选章 → AddDownloadExt → downloading 队尾 → _saveInfo → newDownload.json
                              ↓ 空闲时启动队首
          onStart → getLinks → downloadCover → 按章调度多张图片
                              ↓              ↘ 出错 → retry → 暂停并通知
              _onFinish → toDownloadedItem → download.db → 启动下一项
```

1. 默认目录为 `App.dataPath/download`，`settings[22]` 可指定路径。启动先经 `lib/tools/io_tools.dart` 的 `checkDownloadPath`，再由管理器 `_getPath` 确定目录，Android 还会创建 `.nomedia`。排查“下载消失”时先核对实际路径。
2. 普通任务按队首逐本执行，同一章由 `_scheduleTasks` 按 `settings[79]` 限制并发。`_ImageDownloadWrapper` 消费进度流，按字节识别扩展名并写入以页下标命名的文件。`start` 按页等待结果，推进计数并保存进度。`pause` 递增 `_runtimeKey` 使旧循环失效，`stop` 还会清理目录。失败重试按 4、8、16、32 秒退避，超过次数后触发 `_onError`。
3. 恢复依赖 `newDownload.json` 的 `downloading` 数组。`toBaseMap` 保存 `type.index`、章节链接、目录、进度和 `finishedTasks`，`downloadingItemFromMap` 按整数分派。`_getInfo` 将整轮读取放在同一异常处理内，单个坏项或缺失自定义源可能导致原文件被删除并按已读队列重写。排障先复制队列。`MainPageState._checkDownload` 会询问是否继续。
4. 完成时 `_onFinish` 把队首移到 `_finishing`，`_record` 统计大小后由 `_addToDb` 将 ID、目录、大小、时间及模型 JSON 写入 `download.db` 的 `download` 表，再保存队列。入库前 `_finishing` 里的任务不在 `downloading` 中，但仍随队列保存和导出，下一项也等它入库后才开始。入库失败会放回队首并报错。`getDirectory` 负责 ID 到目录名的映射。普通封面为 `cover.jpg`，有章节时图片放在章节号子目录，无章节时直接放漫画目录。`_initDb` 仅在数据库缺失时尝试迁移旧 `info.json`，仅留图片无法依靠这段逻辑重建完整索引。
5. `_getComicFromJson` 依次识别含连字符的自定义 ID、内置前缀、纯数字 EH 和兜底哔咔。自定义 `generateId` 可先用 `matchBriefIdReg` 取第一个捕获组，再拼 `<source>-<id>`。改 ID 格式要同步核对入队、反序列化、收藏和读图。

两个特殊入口容易漏查。`lib/network/favorite_download.dart` 的 `FavoriteDownloading` 按收藏类型补详情并委托具体下载模型。`lib/network/eh_network/eh_download_model.dart` 的 `EhDownloadingItem` 仅在 `downloadType == 0` 时走普通流程，归档模式另用 `_IsolateDownloader`、`FileDownloader` 和 ZIP 解压。

## 5. 阅读器与进度

`lib/pages/reader/comic_reading_page.dart` 是 `pica_reader` 库入口。下列文件均位于 `lib/pages/reader/`。

- `ComicReadingPage` 构造时注册 `ComicReadingPageLogic`。`loadInfo` 等待 `ReadingData.loadEp(logic.order)`，成功后更新 `logic.urls`，失败则设置 `errorMessage`。`reading_logic.dart` 管翻页、跳章、键盘和自动翻页，`auto_scroll.dart` 管上下连续模式的匀速自动滚动，`next_book.dart` 和 `next_book_page.dart` 管看完后的接着看页，`touch_control.dart` 管触控，`tool_bar.dart` 和 `eps_view.dart` 管工具栏与选章。
- `reading_data.dart` 先查 `downloadId` 是否入库，再按章判断。命中时由 `getEpLength` 或 `getComicLength` 统计文件数，返回等长空字符串列表，`createImageProvider` 选 `FileImageProvider`，最终调用 `getImageAsync`。有空 URL 可能正是本地路径生效。未下载章节调用 `loadEpNetwork`，再由 `StreamImageProvider` 消费网络图片流。哔咔通过 `getComicContent` 加载页列表，自定义源用 `loadComicPages`。
- `reading_type.dart` 定义左右、上下、连续和双页模式。`image_view.dart` 使用 `ScrollablePositionedList.builder` 或 `PhotoViewGallery.builder`，按 `settings[28]` 预加载。阅读器进入和退出时清理 `BaseImageProvider` 缓存并分别将上限设为 100 MiB 和 50 MiB。
- `logic.index` 变化触发 `_updateHistory`，通过 `HistoryManager.saveReadHistory` 保存。章节漫画的首章首页和末章末页会把进度写为 `(0, 0)`，无章节漫画首页也归零，是否看完过另记在 `finished` 列，旧记录为空，用 `History.isFinished` 判断。入口通过 `findSync(readingData.id)` 查历史，更新处强制解包 `history!`，新阅读入口需要先确保历史存在。

| 场景 | 编号约定 |
| --- | --- |
| 章节 | 阅读器 `order` 从 1 开始，`downloadedEps` 存零基下标，`checkEpDownloaded` 检查 `ep - 1`。无章节读图传 `ep = 0` |
| 页码 | 展示页通常从 1 开始，分页模式有跳章占位页，图片列表与文件从 0 开始。双页恢复另看 `_getIndex`、`_getPage` |
| 自定义源 | 章节 ID 按 `eps.keys` 的顺序取。`CustomReadingData.loadEpNetwork` 接受无章节，`buildImageKey` 却使用 `eps!`，需覆盖无章节在线读图 |

## 6. 本地数据与同步

`App.dataPath` 来自 `getApplicationSupportDirectory`，`App.cachePath` 来自 `getApplicationCacheDirectory`。下表的相对文件名以支持目录为基准，下载目录另按第 4 节处理。

| 数据 | 实现与兼容边界 |
| --- | --- |
| `settings` 与 SharedPreferences | `lib/base.dart` 的 `Appdata.readSettings` 从 JSON 列表读取，兼容旧偏好。搜索、收藏标签、屏蔽词、首次使用标记等另存偏好。`readDataFromJson` 保留本机下载路径 `[22]` 与认证开关 `[13]` |
| `comic_source/` 与 `cookies.db` | 源脚本和 `<key>.data` 同目录，`ComicSource.saveData` 直接序列化 JSON，可能含账号和令牌。`lib/network/cookie_jar.dart` 管理 SQLite Cookie |
| `history.db` | `lib/foundation/history.dart` 的 `history` 表以 `target` 单列为主键，这是旧版留下的限制：不同漫画源的编号相同时只能存一本。`HistoryType.conflictsWith` 判断是否撞号，撞号时保住原来那条，另一本当作没有记录、进度不保存，阅读器打开时提示。读取时把漫画源传给 `findSync`，写入由 `addHistory`、`saveReadHistory` 检查。漫画源认不出来的旧记录照常使用。`lib/foundation/image_favorites.dart` 共用此库，`image_favorites` 主键为 `(id, ep, page)`。`read_clock` 记阅读位置的先后，只有显示过的页才有，等于该行的 `time`。`read_removed` 按 `(target, type)` 暂存已删历史的时间，一周后清掉，重看时只与不撞号的记录比较（打开数据库时在事务内升级表结构并替换同名触发器）。`favorite_clock` 记收藏加入和删除的先后，两者的新时间都取现在，且只比同一条目的旧时间晚（合并系列还要晚于同系列各册），放在这里是因为旧版会把收藏库里的每张表当成收藏夹 |
| `local_favorite.db` | `lib/foundation/local_favorites.dart` 按文件夹建表，以 `(target, type)` 为主键，另有 `folder_order`、`folder_sync`。封面目录为 `favoritesCover`。网络收藏转本地见 `lib/network/net_fav_to_local.dart`。增删、移动收藏须经 `_change`，与 `favorite_clock` 同时写入。`addComic`、`addComics`（批量，一次写入）和 `createFolderWith`（新建并装满）写不进去会抛错且什么都不留，封面在之后后台下载。按钮用 `tryAddComics`，失败时提示返回的错误 |

**类型编号不能混用。** 例如 `HistoryType.nhentai` 是 5，`FavoriteType.nhentai` 是 6，`ComicType` 还保留 `htFavorite`。自定义源 `intKey` 来自 `key.hashCode`，反查依赖已加载的源。重命名、停用和哈希冲突都可能影响旧记录解析。

### 导出、WebDAV 与恢复

- `lib/tools/io_tools.dart` 的 `exportDataToFile` 用 `compute` 调 `_exportData`，把 `appdata`、收藏库、历史库、Cookie 库及图源目录中的文件写入 ZIP 格式的 `.picadata`，可选递归加入下载目录。与单独导出漫画 ZIP 或 PDF 分开处理。
- `lib/network/webdav.dart` 的 `Webdav.uploadData` 读取 `settings[45]` 的配置，将秒级时间戳写入 `[46]`，调用 `exportDataToFile(false, ...)` 上传快照，排除下载文件。`downloadData` 选远端最大数字版本，常规同步遇同版本会跳过。主页面初始化和相隔超过两小时的生命周期检查会触发 `syncData`。多设备写入时注意时间戳与整包覆盖风险。
- `importData` 先释放 Cookie 与下载管理器，解压到 `dataTemp`。`DownloadManager.dispose` 会对队列逐项调用 `stop`，可能清理未完成的文件。通过版本检查后，收藏与历史经 `local_favorite_temp.db`、`history_temp.db` 中转，图源目录、Cookie 和包内携带的下载目录可直接替换本机数据。`finally` 重载图源、Cookie、下载管理器并清理临时目录。之后应用偏好、读取收藏并更新历史。
- **旧快照也要测试。** 传入路径时启用版本检查，旧版本在解压回调里提前返回 JSON，外层记录版本提示后仍会执行 `readDataFromJson`。手动选文件和 WebDAV 传路径的行为有差异。恢复测试应在隔离副本上比较设置、收藏、历史和下载文件，避免依赖单个返回值。

## 7. 平台边界

| 平台 | 原生入口与 Dart 对接 |
| --- | --- |
| Android | `android/app/src/main/kotlin/com/github/pacalini/pica_comic/MainActivity.kt` 处理音量事件、截图限制、代理、常亮和系统设置。对照 `lib/tools/key_down_event.dart`、`lib/tools/block_screenshot.dart`、`lib/tools/keep_screen_on.dart`、`lib/network/http_client.dart`。`lib/tools/background_service.dart` 的 Workmanager 回调用于哔咔打卡，漫画队列在应用内执行 |
| iOS | `ios/Runner/AppDelegate.swift` 注册通知、代理、常亮和音量通道。`VolumeStreamHandler` 仅保存或清空事件接收器，未见发送音量事件的实现。`ios/Runner/Info.plist` 开启文件共享与就地打开。`lib/tools/ios_files_backup.dart` 在 Documents 下创建 `PicaComic_Backup`，使用 `pica_metadata.json` 和 `.pica_part` 临时文件，独立于 WebDAV |
| Windows | `windows/runner/main.cpp` 创建 Win32 窗口并把参数交给 Dart。`lib/main.dart` 使用名为 `font` 的字体，打包脚本才注入 `fonts/NotoSansSC-Regular.ttf`。自动滚动时的常亮由 `lib/tools/keep_screen_on.dart` 经 `dart:ffi` 调用 `SetThreadExecutionState` |
| macOS | `macos/Runner/MainFlutterWindow.swift` 创建 Flutter 控制器、注册插件并调用 `hiddenWindowAtLaunch`，窗口显示逻辑还需看 Dart 入口 |
| Linux | `linux/my_application.cc` 创建 GTK 宿主、传递启动参数并注册插件。WebView 依赖与构建包见下节 |

`lib/pages/webview.dart` 中 `AppWebview` 使用 `flutter_inappwebview`，`DesktopWebview` 封装 `desktop_webview_window`。检查跨端登录时同时核对 WebView 可用性、Cookie 传递以及主窗口和独立窗口的生命周期。

## 8. 从源码到构建产物

本地命令见 [开工指南](../AGENTS.md)。`.github/workflows/` 下四个工作流均仅声明 `workflow_dispatch`，构建任务使用 Flutter stable x64。以下按仓库配置列出，运行时还需核对 runner 镜像、Action 版本与实际上传结果。

| 工作流 | 执行步骤与交付物 |
| --- | --- |
| `main.yml` · Build IOS | `macos-15-intel` 优先 Xcode 16.4，缺失时沿用默认版本。`flutter pub get` 后仅对 `lib/tools/ios_files_backup.dart` 执行 `flutter analyze --no-fatal-infos --no-fatal-warnings lib/tools/ios_files_backup.dart`。`flutter build ios --release --no-codesign` 后把 `Runner.app` 移到 `Payload/`，在 `build/ios/iphoneos` 内执行 `zip -r app-ios.ipa Payload`，上传未签名 IPA |
| `main.yml` · Build_MacOS | 输入 `build_macos` 默认关闭。开启后独立运行 `flutter build macos --release`，以 `macos-build.zip` 为 artifact 名上传 `build/macos/Build/Products/Release/pica_comic.app` |
| `ios_simulator.yml` | `macos-15` 直接切换 Xcode 16.4，运行 `flutter build ios --simulator --no-codesign`，以 `build_files` 上传模拟器目录。使用 `actions/upload-artifact@v3` 和写死的 runner 路径，迁移时优先检查这两处 |
| `linux.yml` | `ubuntu-latest` 安装 Ninja、GTK、WebKit 和 `flutter_to_debian`，运行 `python3 debian/build.py` 与 `dart run flutter_to_arch`。清理 Arch 中间文件后，`deb_build` 来自 `build/linux/x64/release/debian`，`arch_build` 来自 `build/linux/arch/` |
| `delete_old_workflows.yml` | 手动清理运行记录，默认保留 30 天、每工作流至少 6 次，可指定过滤条件与 `dry_run` |

本地构建另有三处差异。

- Android 的 `android/app/build.gradle` 配置 `arm64-v8a`、`x86_64` 和通用 APK，自定义输出名带版本号。签名文件在 Gradle 配置时读取。
- 在干净的 Windows 工作区用 Flutter 3.50.3 和 VS 2022 C++ 工具运行 `powershell -ExecutionPolicy Bypass -File tool/build_windows.ps1 -Flutter E:\PicaDevSDK\flutter\bin\flutter.bat -OutDir build\packages`，即可安装锁定依赖、编译、检查 DLL 并生成带提交号的 x64 便携 ZIP。脚本退出时恢复锁文件和生成文件，首次构建需要联网，启动测试另见 `tool/smoke_windows.ps1`。
- `windows/build_windows.py` 临时追加字体配置，调用 `flutter build windows`，用 `tar` 打包 `build/windows/x64/runner/Release`，再填充 `windows/build.iss` 并调用 `iscc`。检查 `build/windows` 下的 ZIP、安装包及安装脚本枚举的 DLL。
- `debian/build.py` 暂时替换 `debian/debian.yaml` 和 `debian/gui/pica-comic.desktop` 的版本，调用 `flutter build linux` 和 `$HOME/.pub-cache/bin/flutter_to_debian`。两套 Python 脚本都未用 `check=True` 强制传播子进程失败，也没有用 `finally` 保证模板恢复。核对构建日志、产物时间与工作树差异。

**发布边界**　现有工作流上传 Actions 产物，没有创建标签、发布 GitHub Release 或运行完整测试套件的步骤。`lib/network/update.dart` 的 `getLatestVersion` 查询 `Pacalini/PicaComic` 的最新 Release，`checkUpdate` 与 `lib/foundation/def.dart` 的 `appVersion` 比较。排查“构建成功但收不到更新”时核对 Release、标签和应用内版本。
