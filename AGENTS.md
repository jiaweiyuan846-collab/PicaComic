# Pica Comic 开工指南

Flutter / Dart 多图源漫画客户端，包名 `pica_comic`。六个内置源与 QuickJS 自定义源共用浏览、阅读、下载、收藏和 WebDAV 同步。按任务查下表，需要追调用链、数据格式或产物时看 [架构导览](docs/architecture.md)。已有图源与代理说明在 [doc/comic_source.md](doc/comic_source.md)、[doc/hosts.md](doc/hosts.md)，注意单数目录名。

## 从哪里改

| 任务 | 先读 |
| --- | --- |
| 启动、导航、偏好 | `lib/main.dart` → `lib/init.dart`，`lib/foundation/app.dart`、`lib/base.dart`、`lib/pages/main_page.dart` |
| 页面、组件、状态 | `lib/pages/`、`lib/components/`、`lib/foundation/state_controller.dart`。`StateController.find` 按类型和可选 tag 取最后匹配项 |
| 图源与请求 | `lib/comic_source/comic_source.dart`、`lib/comic_source/built_in/` 和 `lib/network/` 下各源目录。脚本看 `assets/init.js`、`lib/foundation/js_engine.dart`、`lib/comic_source/parser.dart` |
| 图片与阅读 | `lib/pages/reader/comic_reading_page.dart` 及其 `part` 文件，`lib/foundation/image_manager.dart`、`lib/foundation/image_loader/`、`lib/foundation/cache_manager.dart` |
| 下载与恢复 | `lib/network/download.dart` 管队列和 SQLite，`lib/network/download_model.dart` 管单项调度，各源模型实现取图 |
| 历史、收藏、备份 | `lib/foundation/history.dart`、`lib/foundation/local_favorites.dart`、`lib/tools/io_tools.dart`、`lib/network/webdav.dart`、`lib/tools/ios_files_backup.dart` |
| 平台差异 | `android/` Kotlin、`ios/` 和 `macos/` Swift、`windows/` Win32 C++、`linux/` GTK C++。通道两端对照 `lib/tools/` 和 `lib/network/http_client.dart`。`web/` 有页面资源，核心依赖 `dart:io`、原生 SQLite 和 `flutter_qjs`，没有 Web 构建工作流 |

## 根目录命令

安装 Flutter 和 Git，配置目标平台工具链。README 徽章为 Flutter 3.41.6，机器关固定 3.50.3，打包工作流跟随 stable。`pubspec.yaml` 声明 Dart `>=3.3.0`，当前 `pubspec.lock` 要求 Dart `>=3.9.0-0 <4.0.0`、Flutter `>=3.32.0`。多项依赖来自 Git，先沿用锁文件。

```sh
flutter pub get
flutter run -d windows
```

按设备替换 `windows`。Flutter 3.50.3 会强制指定 8 个包的版本，此时 `flutter pub get` 会改写 `pubspec.lock`、`analysis_options.yaml` 和插件注册文件，这些改动勿随手提交。变更后先过下面的机器关，说明实际执行的检查，按影响面手测搜索 → 详情 → 在线翻页 → 分章下载 → 重启续传 → 离线阅读和历史恢复。

### 机器关

一条命令跑完全部测试和 `flutter analyze`，本机（Windows）和云端相同，需要 Flutter 3.50.3：

```sh
powershell -ExecutionPolicy Bypass -File tool/check.ps1 -Flutter <flutter.bat> -NativeLibs <放 zip_flutter.dll 的目录>
```

- 两个路径也可用环境变量 `PICA_FLUTTER`、`PICA_NATIVE_LIBS` 给出，`flutter.bat` 在 PATH 中时可省略。并行数默认 `-Jobs 2`。依赖由 `tool/get_packages.ps1` 按 `pubspec.lock` 加 `tool/flutter_sdk.lock` 安装，不改动已跟踪的文件。
- `zip_flutter.dll` 用 `tool/build_zip_library.ps1 -OutDir <目录>` 从锁定的依赖源码编译，需要 Visual Studio 的 C++ 工具和 CMake，并先跑一次 `tool/get_packages.ps1`。缺少它时真实压缩包的测试会被跳过，算没过。
- **退出码 0、末行是“结果：过”才算过。** 有失败、有错误、测试没跑完、提示总数超过 `tool/analyze_baseline.txt`（不计 `package:flutter/material.dart` 已弃用这一条），或跳过了 `tool/check.ps1` 中 `$allowedSkips` 以外的测试，都算没过。末尾列出原因，完整日志在 `build/check`。
- 新增提示应先修掉。确实要接受时加 `-UpdateBaseline` 并提交基准文件，在提交说明里写明理由。

推送到 `jiaweiyuan846-collab/**` 分支会自动运行 `.github/workflows/test.yml`：`Check` 跑机器关，`Windows_App` 编译 Windows 版并断网启动 20 秒。没过时日志在该次运行的 Artifacts 中。

| 平台 | 在对应环境运行 |
| --- | --- |
| Android | `flutter build apk --release`。`android/app/build.gradle` 使用 Java 17、NDK 28.0.13004108，配置阶段就读本地 `android/key.properties`，debug 和 release 均需有效的 `storeFile`、`storePassword`、`keyAlias`、`keyPassword`。勿提交密钥 |
| Windows | `flutter build windows` 或 `python windows/build_windows.py`，后者含字体、ZIP 和安装包，需 `tar` 与 Inno Setup 的 `iscc` |
| Linux | `flutter build linux`。打包先装 `ninja-build libgtk-3-dev webkit2gtk-4.1`，依次执行 `dart pub global activate flutter_to_debian`、`python3 debian/build.py`、`dart run flutter_to_arch` |
| iOS / macOS | 在 Mac 上按目标执行 `flutter build ios --release --no-codesign`、`flutter build ios --simulator --no-codesign` 或 `flutter build macos --release`。真机 IPA 仍需签名 |

除 `test.yml` 外，GitHub Actions 均在 Actions 页手动触发。`.github/workflows/main.yml` 构建 iOS，勾选 `build_macos` 时另建 macOS 产物，`ios_simulator.yml` 和 `linux.yml` 各自独立。产物在对应运行的 Artifacts 中。`delete_old_workflows.yml` 会清理运行记录。当前没有交付 Android、Windows 安装包或自动发布 Release 的工作流。

## 改动前先核对

- `appdata.settings` 按位置保存字符串，新增项保留旧下标和默认值。内置开关 `[82]` 按 `lib/foundation/def.dart` 的 `builtInSources` 排列。改版本同时检查其中的 `appVersion` 与 `pubspec.yaml`。
- 保留图源 key、下载 ID、`DownloadType` 顺序。读图页下标从 0 开始，有章节时章节号从 1 开始，`downloadedEps` 从 0 开始。改动要验证旧队列、旧数据库与无章节漫画。
- `utils/check_translation.dart` 会重写 `assets/translation.json` 并移除未匹配项。桌面打包脚本临时改模板，运行后检查 `git diff` 和实际产物。
- 只加载可信图源。`.picadata` 可能含账号、Cookie、脚本和下载文件，导入会替换部分目录。用隔离数据验证，日志、备份和签名材料勿入库。
