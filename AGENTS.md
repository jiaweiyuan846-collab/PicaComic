# Pica Comic 工程开工指南

Flutter / Dart 跨平台多图源漫画客户端，包名 `pica_comic`，当前应用版本 `4.2.11+4211`（见 `pubspec.yaml` 与 `lib/foundation/def.dart` 的 `appVersion`）。六个内置图源与 QuickJS 自定义图源共用浏览、阅读、下载、本地收藏、跨设备续看与 WebDAV 同步，另附独立 Windows 局域网超分伴随程序 `windows_hd/`。

需要追调用链、状态机、表结构或同步协议时，请配合阅读 [架构导览](docs/architecture.md)。专题参考文档（注意单数 `doc/` 与复数 `docs/` 目录区别）：

- 验收基线：[阅读器验收对照表](docs/acceptance-reader.md)、[下载与同步验收对照表](docs/acceptance-sync.md)
- 图源与网络：[doc/comic_source.md](doc/comic_source.md)、[doc/hosts.md](doc/hosts.md)
- 本地书库与超分：[doc/ios-search-library.md](doc/ios-search-library.md)、[doc/lan-hd.md](doc/lan-hd.md)、[doc/lan-hd-verification.md](doc/lan-hd-verification.md)

## 1. 技术栈与核心目录

- **核心框架**：Flutter / Dart（`pubspec.yaml` 声明 Dart `>=3.3.0`，当前 `pubspec.lock` 要求 Dart `>=3.9.0-0 <4.0.0`、Flutter `>=3.32.0`；机器关与 Codemagic 固定 Flutter `3.50.3`）。
- **关键原生与底层依赖**：`sqlite3` / `sqlite3_flutter_libs`（本地数据库）、`flutter_qjs`（QuickJS 扩展图源）、`zip_flutter`（ZIP 归档与 `.picadata` 备份）、`dio` / `dio_http2_adapter`、`webdav_client`、`flutter_inappwebview` / `desktop_webview_window`、`local_auth`、`window_manager`。
- **桌面伴随工具**：`windows_hd/`（.NET 8 + ONNX Runtime DirectML 局域网 2× 超分服务端，独立于 Flutter 构建）。

| 任务域 | 入口与核心模块 |
| --- | --- |
| 启动、导航、偏好、锁屏 | `lib/main.dart` → `lib/init.dart`，`lib/foundation/app.dart`、`lib/foundation/app_page_route.dart`、`lib/base.dart`、`lib/pages/main_page.dart`、`lib/pages/auth_page.dart` |
| 页面、组件、状态控制 | `lib/pages/`、`lib/components/`、`lib/foundation/state_controller.dart`（`StateController.find` 从末尾取匹配项，`findAll` 遍历同类活跃页面） |
| 图源注册与网络请求 | `lib/comic_source/comic_source.dart`、`lib/comic_source/built_in/`（6 个内置源）、`lib/network/` 各源目录；JS 源看 `assets/init.js`、`lib/foundation/js_engine.dart`、`lib/comic_source/parser.dart` |
| 阅读器与图片管线 | `lib/pages/reader/comic_reading_page.dart`（`pica_reader` 库，含 13 个 `part` 文件），`lib/foundation/image_manager.dart`、`lib/foundation/image_loader/`、`lib/foundation/cache_manager.dart` |
| 下载队列、书库查重、系列 | `lib/network/download.dart`、`lib/network/download_model.dart`、`lib/tools/page_files.dart`、`lib/tools/image_check.dart`、`lib/library/`（`series.dart`、`search.dart`、`fingerprint.dart`、`scan.dart`、`recycle.dart`）、`lib/pages/download_page.dart`、`lib/pages/library_check.dart`、`lib/pages/all_search.dart` |
| 历史、收藏、备份与同步 | `lib/foundation/history.dart`、`lib/foundation/image_favorites.dart`、`lib/foundation/local_favorites.dart`、`lib/network/webdav.dart`、`lib/tools/io_tools.dart`、`lib/tools/zip_check.dart`、`lib/tools/device_error.dart`、`lib/tools/ios_files_backup.dart` |
| 局域网高清增强（HD） | `lib/hd/client.dart`、`lib/hd/library.dart`、`lib/hd/panel.dart`、`windows_hd/` |
| 平台原生宿主 | `android/`（Kotlin）、`ios/` 与 `macos/`（Swift）、`windows/`（Win32 C++）、`linux/`（GTK C++）。平台通道与 FFI 对照 `lib/tools/` 和 `lib/network/http_client.dart`。`web/` 仅有占位资源，核心依赖 `dart:io` 与原生库，无 Web 构建 |

## 2. 近期核心功能改动点与防回归注意事项

所有功能改动与缺陷修复必须遵守以下两条验收铁律：

1. **铁律一（真实可见/可验证才算完成）**：没真正渲染显示、下完校验、合并落盘的内容，绝不能记成「看过」「下完」「已合并」「成功」。
2. **铁律二（失败必保原数据）**：任何一步失败、中断或冲突，原有的漫画、备份、设置、登录信息必须完好保留，界面如实报错，且下一次操作能自行恢复。

### 2.1 连续阅读自动接下一章

- **关键代码**：`lib/pages/reader/reading_chapters.dart`（`ChapterWindow`、`ReaderChapter`、`ChapterGap`）、`lib/pages/reader/reading_logic.dart`、`lib/pages/reader/reading_data.dart`，受 `appdata.settings[90]`（默认 `"1"`）控制。
- **防回归要点**：
  - 仅当目标图片真正加载并显示在屏幕上（`_isShown`）时才更新 `seen` 并写入 `history.db`；图片占位/转圈/失败、选章地址失败、退出后延迟返回的旧请求一律不得改写进度。
  - 六种阅读模式（`ReadingMethod`：`leftToRight`、`rightToLeft`、`topToBottom`、`topToBottomContinuously`、`twoPage`、`twoPageReversed` 含 `implicitData[1]` 首页单张）、1～2 页极短章、末章、中途开关 `settings[90]` 均需验证。
  - 列表页数与本地下载不一致（在线 4 页 / 本机 6 页或反向）时，必须经 `ReadingData.isChapterEnd` 与 `_hasLocalPagesAfter` 校验，未展示的本地后续页不可标为已读或看完。
  - 合并系列阅读（`SeriesReadingData`）按单卷分别维护历史记录，仅当单卷最后一章且末页可见时才标该卷 `finished = true`。
  - 跨源同 ID 漫画通过 `HistoryType.conflictsWith` 与 `HistoryManager.findOther` 保护先存记录，撞号时不覆盖原进度并在阅读器打开时提示。

### 2.2 匀速自动滚动

- **关键代码**：`lib/pages/reader/auto_scroll.dart`（`AutoScroll`、`AutoScrollBar`、`AutoScrollSpeedSetting`），`lib/tools/keep_screen_on.dart`（`setWindowsDisplayRequired`），速度存在 `appdata.settings[91]`（单位逻辑像素/秒，范围 `20..600`，默认 `"120"`）。
- **防回归要点**：
  - 仅在上到下连续模式（`ReadingMethod.topToBottomContinuously`）启用，由 `AutoScrollBar` 的 `Ticker` 按单帧耗时推进（单帧截断 `100ms` 防卡顿跳页）。
  - 屏幕内任一图片未加载或加载失败、下一章加载中或失败（`_screenStatus != ComicImageStatus.loaded`）、手势按住/惯性滚动中、工具栏或其它路由弹窗遮挡（`_route?.isCurrent == false`）、应用切后台/锁屏（`didChangeAppLifecycleState`）时必须停住，严禁跳过未显示图片或将未看到页记为已读。
  - Windows 下滚动期间调用 `setWindowsDisplayRequired(true)` 维持亮屏，停止或退出阅读器必须释放。
  - 滚动到达末页后停止自动滚动并按 `_openNextBookLater` 延迟展开「接着看」页；期间任何触摸、滚动、跳转或旋屏必须取消定时器。

### 2.3 看完一本后的「接着看」页

- **关键代码**：`lib/pages/reader/next_book.dart`（`NextBook`、`NextBookFinder`、`NextBookReason`）、`lib/pages/reader/next_book_page.dart`（`NextBookView`、`NextBookSheet`），受 `appdata.settings[92]`（默认 `"1"`）控制。
- **防回归要点**：
  - 推荐优先级：同系列（`SeriesTitle`）→ 同收藏夹（优先未读）→ 本机同作者 → 在线搜同作者；后找到的结果仅追加到列表尾部，禁止重排已展示卡片。
  - 断网判定通过 `_canConnect` 探活并监听 `AppHttpAdapter.responses`：未登录哔咔、自定义源已被移除或服务器返回错误均不等于断网；真正离线时仅推荐可离线打开的已下载漫画（`NextBook.opensOffline`），部分下载漫画若上次停在未下载章节则不强行跳到其他章节改写进度。
  - 末页未真正显示时（`!logic.hasSeenEnd`），顶部须明确提示未记为看完；连续模式通过 `NextBookSheet` 覆盖且 `dispose` 时必须重置 `_nextBookOpen` 与回调引用。
  - 页面内删除下载前必须检查 `DownloadManager().isQueued(id)`，取消删除或删除失败不得误报成功；通过 `openNext` 切到下一本时，新旧阅读器通过 `replaced` / `replacing` 交接系统 UI 与缓存清理。

### 2.4 换设备接着看与 WebDAV 同步

- **关键代码**：`lib/network/webdav.dart`（`Webdav`、`WebdavBackups`、`SyncState`）、`lib/foundation/history.dart`（`read_clock`、`read_removed`、`mergeBackup`）、`lib/foundation/local_favorites.dart`（`FavoriteClock`、`_change`、`mergeBackup`）、`lib/tools/io_tools.dart`（`importBackup`、`exportDataToFile`）。
- **防回归要点**：
  - `history.db` 中的 `read_clock` 按 `target` 存储阅读时钟，不按 7 天清理。删除历史时，触发器按 `(target, type)` 将已知时钟写入 `read_removed`，再移除对应的 `read_clock`。仅 `read_removed` 按 `tick` 保留最近 7 天的记录。进度写入时结合服务端 HTTP `Date` 校正的 `SyncState.clockOffset`，确保新时钟晚于本条目及合并阅读时同系列各卷的已知时间，其他漫画的异常时间戳不得污染本条目。
  - 收藏增删墓碑存于 `history.db` 的 `favorite_clock` 表（避免旧版把 `local_favorite.db` 内所有表当收藏夹），增删/移动必须走 `_change` 同事务落盘；一边删收藏、另一边离线后再同步时，旧设备不得把已删收藏带回；`restore` 与 `manual` 导入需区分语义。
  - 活跃阅读器打开时收到自动同步，必须保留 `settings[9]`、`[90]`、`[92]`（自动滚动中额外保留 `[91]`）及当前在看漫画的进度，不能把正在看的页面顶跳或改坏配置。
  - 同步经 `Webdav.exclusive` 全局串行（互斥 `clearAppdata` 与手动导入）。上传先写 `.part`，有大小信息时核对大小，仅在缺失大小信息时回读比对（`_compare`）。`MOVE` 发布为 `<version>.picadata` 后必须回读比对，通过后才记录 `own` 并清理旧包。只清理与 `own` 身份匹配、且具备 `mTime` 或非空 `ETag` 的本机当日旧包。仅当 `ETag` 以双引号（`"`）开头时，删除请求才附带 `If-Match`。损坏包留存云端不擅自删除。
  - `isDeviceError`（`lib/tools/device_error.dart`）区分本机存储/锁库故障与云端包损坏，严禁把本机读失败当成备份损坏而降级旧快照。

### 2.5 下载、导出与导入队列

- **关键代码**：`lib/network/download.dart`、`lib/network/download_model.dart`、`lib/tools/io_tools.dart`、`lib/tools/page_files.dart`、`lib/tools/image_check.dart`、`lib/tools/zip_check.dart`、`lib/foundation/cache_manager.dart`。
- **防回归要点**：
  - **两步空档防护**：下载完成时先移入 `_finishing`，将 `finishingAt` 持久化写入 `newDownload.json`（临时文件 `.tmp` 原子改名）后再写 `download.db`；入库前仍随队列保存和导出，失败自动回退队首。启动时 `_isRecorded` 仅移除带有 `finishingAt` 且库内时间不早于该标记的条目。
  - **完整性与在途文件防护**：下载落盘前经 `isUsableImage`（结构校验 `isWholeImage` + 解码校验 `canDecode`）拦截截断图；导出的 ZIP 经 `_CheckedZip` 与 `zipEntries` 核对条目数与大小，写入目标优先 `.part` 原子改名或 `_writeInPlace` 失败保护旧备份；`_isUnfinished` 排除下载临时文件与 `.pica-hd-work` / `.pica-del-*`；`CacheManager._writing` 防止清理缓存误删正在写入的图。
  - **换目录与整库恢复**：`updatePath` 禁止与应用数据目录重叠，下载/入库进行中拒绝目录变更与删除；`replaceLibrary` 与 `importBackup` 须先完整解压校验再切换，失败全量回滚（若回滚源码或 Cookie 再次失败，原件保护至 `App.dataPath/import_recovery` 并标注 `.keep`）。
  - **等待弹窗与应用锁**：`AuthPage.show()` 置顶 `AppPageRoute(pinned: true)`，异步任务完成关闭自身对话框时不得把应用锁页关掉，且锁屏期间阻止侧栏展开。

## 3. 团队协作与交付红线

- **文件编码与格式**：文档与结构化配置文件统一 **UTF-8 无 BOM、LF 换行**。提交前必须执行 `git diff --check` 确认无尾随空白或冲突标记。
- **实证交付与独立审查**：每次交付必须绑定当前分支名、本地 `commit` 哈希以及实际运行过的命令与输出摘要；禁止凭记忆声称通过，禁止自审放行（由独立评审或机器关核验）。
- **公开仓库脱敏与凭据红线**：本仓库为公开 GitHub 仓库。严禁提交或向文档/代码/测试中写入任何 WebDAV 地址/账号/密码、Cookie、`.picadata` 备份、日志文件、Android 签名材料（`android/key.properties`）、个人邮箱或含个人用户名/本机盘符的绝对路径（文档与命令示例一律使用 `<placeholder>` 或环境变量）。
- **Git 与数据边界**：未经明确授权，**严禁合并主分支、严禁 `git push`、严禁改动或覆盖真实用户数据目录**。所有测试与启动冒烟必须在隔离临时目录中执行。
- **兼容性红线**：
  - `appdata.settings` 按下标持久化字符串（当前已使用至 `[92]`），新增项必须追加在末尾并保留旧下标默认值；内置源开关 `[82]` 按 `lib/foundation/def.dart` 的 `builtInSources` 顺序排列。
  - 保留既有图源 key、下载 ID 规则、`DownloadType` / `HistoryType` / `FavoriteType` 枚举值顺序。
  - 读图页下标从 0 开始，有章节漫画章节号 `order` 从 1 开始、`downloadedEps` 从 0 开始、无章节读图 `ep = 0`。改动必须兼容旧队列、旧数据库与无章节漫画。
  - `utils/check_translation.dart` 会直接改写 `assets/translation.json` 并删除未匹配条目；桌面打包脚本可能临时改写模板，执行后务必检查 `git diff`。

## 4. 本地检查与测试机器关

### 4.1 机器关一键命令（Windows 本机与 CI 一致）

本仓库通过 `tool/check.ps1` 运行全部自动化测试（当前 `test/` 下共 55 个 `*_test.dart`）与 `flutter analyze`，固定使用 **Flutter 3.50.3** 与锁定依赖（`pubspec.lock` + `tool/flutter_sdk.lock`），不改写任何已跟踪文件。

> 注：若本机未将 `flutter.bat` 加入系统 `PATH`（常见于多版本 SDK 环境），需通过 `-Flutter` 参数或环境变量 `PICA_FLUTTER` 指定路径；本地原生压缩库目录通过 `-NativeLibs` 或 `PICA_NATIVE_LIBS` 传入。

```powershell
# 1. 安装锁定依赖到 .dart_tool/pica_packages（不改动 pubspec.lock）
powershell -ExecutionPolicy Bypass -File tool/get_packages.ps1 -Flutter <flutter.bat>

# 2. 编译 zip_flutter.dll（需 Visual Studio 2022 C++ 工具链与 CMake）
powershell -ExecutionPolicy Bypass -File tool/build_zip_library.ps1 -OutDir <native_libs_dir>

# 3. 执行完整机器关（默认 -Jobs 2）
powershell -ExecutionPolicy Bypass -File tool/check.ps1 -Flutter <flutter.bat> -NativeLibs <native_libs_dir> -Jobs 2
```

- **通过判定**：退出码为 `0` 且末尾输出 **`结果：过`**。任意测试失败、测试中断未跑完、出现 `tool/check.ps1` `$allowedSkips` 之外的跳过（例如缺少 `zip_flutter.dll` 导致压缩包测试跳过）、静态检查出现 error 或提示数超过 `tool/analyze_baseline.txt`（自动忽略 `package:flutter/material.dart` 弃用 info），均判为不通过。完整日志位于 `build/check/`。
- **可选 GPU 环回测试**：`test/hd_test.dart` 中的真实 Windows DirectML 环回用例是 `$allowedSkips` 内唯一允许跳过的用例；如需本地跑通，请在进程环境设置 `PICA_HD_EXE=<path_to_PicaHD.exe>` 与 `PICA_HD_SAMPLE=<sample_images_dir>`。
- **增量运行单测与注意事项**：
  ```powershell
  $env:PATH = "<native_libs_dir>;$env:PATH"
  & <flutter.bat> test --no-pub -j 2 <test_file_path>
  ```
  - Flutter 3.50.3 直接在根目录执行 `flutter pub get` 会改写 `pubspec.lock`、`analysis_options.yaml` 及插件注册文件，切勿随手提交这些改动。
  - 在测试中调用 `zip_flutter` 解压必须置于独立 `Isolate.run` 中执行，否则可能导致测试进程随机崩溃（表现为 `did not complete`）。
  - 涉及时钟先后或超时的用例应预留足够余量（如 1 小时以上而非数十秒），避免慢盘或高负载误报。
  - 新增静态检查提示应优先修复；确需接受新基准时，使用 `-UpdateBaseline` 更新 `tool/analyze_baseline.txt` 并在提交说明写明原因。

### 4.2 纯文档改动本机快速核验

无需运行 Flutter 测试时，使用本机 `git` 与 PowerShell 核对文档格式与仓库路径有效性：

```powershell
git status -sb
git diff --check
```

## 5. 打包、CI 与发布注意事项

### 5.1 Windows 本地打包

- **推荐方式（干净工作区便携 ZIP）**：在 **干净的 Git 工作区与暂存区** 中，使用 Flutter `3.50.3` 与 Visual Studio 2022 C++ x64 工具链执行：
  ```powershell
  powershell -ExecutionPolicy Bypass -File tool/build_windows.ps1 -Flutter <flutter.bat> -OutDir build/packages
  ```
  脚本会自动调用 `tool/get_packages.ps1 -InPlace`、校验下载 `nuget.exe` 的 SHA-256、设置 `CL=/MP4 /utf-8 /D_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS`、通过 `dumpbin.exe` 校齐二进制依赖并复制 MSVC x64 CRT DLL、输出 `PicaComic-windows-x64-<short_sha>.zip`，并在 `finally` 中恢复 `pubspec.lock`、`analysis_options.yaml` 与各平台生成的插件注册文件。首次构建需要联网拉取依赖。
- **启动冒烟验证**：`powershell -ExecutionPolicy Bypass -File tool/smoke_windows.ps1` 仅在无本机应用数据的干净环境中运行。应用在 20 秒内退出即判失败。满 20 秒后，脚本仅采样一次并打印应用已建立的外部 TCP 连接数，不据此判定失败。CI 通过 `.github/workflows/test.yml` 中的防火墙规则阻断应用出站连接。
- **传统脚本**：`python windows/build_windows.py` 额外处理 `fonts/NotoSansSC-Regular.ttf` 与 Inno Setup（`iscc`）安装包，但未做异常退出传播和 `finally` 模板恢复，运行后须人工检查 `git diff` 与产物目录。

### 5.2 iOS（Codemagic 与 GitHub Actions）及其他平台

| 平台 / 渠道 | 入口与核心注意事项 |
| --- | --- |
| **iOS · Codemagic** | `codemagic.yaml` 定义 `ios-unsigned` 工作流（`mac_mini_m2`，仅手动在网页触发）。锁定 Flutter `3.50.3` + Xcode `16.4` + CocoaPods `default`，运行 `flutter pub get` → `flutter build ios --release --no-codesign`，将 `Runner.app` 打包为未签名 `build/ios/iphoneos/app-ios.ipa`。真机安装需自行签名，务必保持原 Bundle ID 与应用容器，覆盖安装前先备份数据 |
| **iOS / macOS · GitHub Actions** | `.github/workflows/main.yml` 手动触发：`Build_IOS` 运行于 `macos-26` + Flutter `stable` `arm64`（优先 Xcode 16.4），先分析 `lib/tools/ios_files_backup.dart` 再生成未签名 `app-ios.ipa`；勾选 `build_macos` 时另在 `macos-15-intel` + `x64` 构建 `pica_comic.app`。模拟器包见 `.github/workflows/ios_simulator.yml` |
| **自动化验证 CI** | `.github/workflows/test.yml` 在推送 `jiaweiyuan846-collab/**` 分支或手动触发时运行于 `windows-2022`（固定 Flutter `3.50.3`）：`Check` 作业跑完整 `tool/check.ps1`，`Windows_App` 作业编译 Release 并配置出站防火墙阻断后执行 `tool/smoke_windows.ps1`。失败日志上传至对应 Run 的 Artifacts |
| **Android** | `flutter build apk --release`。`android/app/build.gradle` 使用 Java 17、NDK `28.0.13004108`，配置阶段即读取本地 `android/key.properties`（debug 与 release 均需要有效配置），切勿提交密钥文件 |
| **Linux** | `flutter build linux`。打包需 `ninja-build`、`libgtk-3-dev`、`webkit2gtk-4.1`，执行 `python3 debian/build.py` 与 `dart run flutter_to_arch`（亦见 `.github/workflows/linux.yml`） |

> **机器关无法替代的真机验证项**：真 iPhone / iPad 的滑动手感与流畅度、真实 WebDAV 服务端兼容性、真实漫画源线上接口变化、长时间连续阅读内存占用，以及签名安装后的升级兼容，均需在真机上实测确认。
