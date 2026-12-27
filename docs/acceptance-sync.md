# 下载、备份与同步验收对照表

验收守则：
1. **没真正显示、下完、合并完的，不能记成「看过」「下完」「已合并」「成功」。**
2. **任何一步失败、中断或冲突，原来的漫画、备份、设置、登录都还在（按字节比，不只数个数），如实报错，下一次能自行恢复。**

运行方式（Windows，带压缩库，不改依赖）：

```powershell
$env:PATH = "<pica-probes>\native;" + $env:PATH
E:\PicaDevSDK\flutter\bin\flutter.bat test --no-pub -j 2
# 第二批题目开工前单独跑：
E:\PicaDevSDK\flutter\bin\flutter.bat test --no-pub -j 2 test/next/device_resume_test.dart
```

---

## 一、动作 × 出错方式对照表

图例：`✅` 通过 · `❌` 失败（真问题，见第三节） · `—` 不适用。

**表中的 `❌` 是出题时的情况。** 这些题后来都随程序的修复通过了，现在全部在机器关里。云端拉取只合并或恢复设置、历史、收藏和图源，不替换本机的下载。

| 动作 | 传到一半断开 | 写到一半中断 / 锁文件 | 目标已有同名 | 校验后被改 | 能解压但缺表 / 缺图 / 缺 appdata | 备份损坏 | 图片只有前几个字节 | 服务器不给文件大小 | 名字只差大小写 | 两台设备时间不准 | 另一台是旧版本 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **下载与续传** | ❌ `sync_download`: mid-transfer disconnect（FileDownloader 断流未捕获异常+定时器崩） | ✅ `download_resume`: 零字节/空预分配；❌ `sync_download`: 坏 `.download` 永久卡死；✅ `sync_download`: 坏 `newDownload.json`、N9 同步保活 | ✅ `archive_test`: 重名覆盖不丢私文件；✅ `download_resume`: 不同后缀覆盖旧页 | ✅ `download_resume`: 下载中缺页报错 | ✅ `download_resume`: 空章节不判完成 | ✅ `archive_test`: 截断/CRC 坏归档不判完成 | ✅ `download_resume`: 截断 JPG/PNG/WebP/GIF；✅ `archive_test`: 坏图；✅ `sync_download`: 截断后重试恢复 | ❌ `sync_download`: FileDownloader 无 Content-Length 静默 0 字节完成；✅ `sync_download`: EH 无长度归档被 zip_check 拦住 | —（页文件名按数字索引，`pageFiles` 忽略大小写） | —（不依赖设备时钟） | —（下载队列与图源格式独立） |
| **换下载目录** | —（纯本地盘转移） | ✅ `download_path`: 源文件被锁/设置写失败回滚；✅ `sync_download`: 下载队列非空拒绝 | ✅ `download_path`: 同名冲突；✅ `sync_download`: 文件与目录同名冲突 | ✅ `download_path`: 校验后原/副本变更均保留并提示 | —（非压缩包） | —（非压缩包） | —（按字节校验复制） | —（无网络） | ✅ `sync_download`: 大小写目录冲突拒绝、同路径大小写为安全无操作 | —（纯本地） | —（旧版目录结构原样搬运） |
| **本地清理与删除**（含 `delete`/`deleteEpisode`/`clearAppdata`/`eraseCache`/`clearIosFilesBackup`/`RecycleBin`） | —（本地操作） | ❌ `sync_download`: 锁文件删漫画先删 DB 再删目录；✅ `library_check`: 回收站事务回滚；✅ `sync_download`: 取消新增章保留已下章、拒删最后章 | ✅ `library_check`: 回收站撤销原位被占拒绝；✅ `sync_import_restore`: `clearIosFilesBackup` 拒删下载目录 | ✅ `library_check`: 回收站清空前原件变更拒绝 | —（非备份） | —（非备份） | —（`library_check` 验完整页） | —（无网络） | —（`RecycleBin` 已按小写查重） | —（纯本地） | ✅ `sync_import_restore`: `clearAppdata` 不向云端传空备份、不删已下载漫画 |
| **收藏夹改名与重排**（代码巡检补入） | —（本地 SQLite） | ❌ `sync_import_restore`: `reorder` 先删表清 `folder_sync` 再重建（非原子） | ❌ `sync_import_restore`: `rename` 丢 `folder_order`（同表名拒绝但顺序丢失） | —（本地 SQLite） | —（本地 SQLite） | —（本地 SQLite） | —（无图片） | —（无网络） | ✅/❌ `sync_import_restore`: `rename` 大小写撞名靠 SQLite 抛错未损坏数据，但正常改名丢顺序 | —（纯本地） | —（本地结构） |
| **手动导入**（`importData()` 含下载库） | —（本地文件） | ❌ `sync_import_restore`: N7 锁文件与写 `settings` 失败时，历史/收藏/标签已半提交未回滚；✅ `backup_test`: 下载库与 Cookie 回滚 | ✅ `backup_test`: 保留用户私有文件；拒盖应用数据目录 | —（先解入独立 staging 目录再验） | ✅ `backup_test`: 缺索引/缺页/空页/坏记录；✅ `sync_import_restore`: `download.db` 缺 `download` 表 | ✅ `backup_test`: 截断/坏历史/坏收藏；✅ `sync_import_restore`: N8 `history.db` CRC 坏 | ❌ `sync_import_restore`: 备份含 12 字节残缺 PNG 通过 `checkLibrary` 并替换健康库 | —（本地文件） | ✅ `backup_test`: 收藏夹大小写合并 | —（手动导入以包内为准） | ✅ `backup_test`: 旧版 `info.json` 迁移；✅ `sync_import_restore`: X5 旧 JSON 导入 |
| **云端恢复**（`Webdav.downloadData(config)`，不含下载目录） | ✅ `webdav_backup`: GET 断流失败不降级 | ✅ `backup_test`: 合并失败不推版本、可重试 | ✅ `backup_test`: 保留本机下载目录设置 `[22]` | —（读到临时文件校验后生效） | ✅ `sync_import_restore`: N5 `emptyZip` 缺 `appdata` 降级或报损坏 | ✅ `backup_test`: 坏历史/收藏/设置/Cookie 均报损且不改本地；✅ `sync_import_restore`: N8 | —（云端快照不含下载目录） | ✅ `backup_test`: 无 size 正常恢复并仍拦截截断包 | ✅ `backup_test`: 收藏夹大小写合并 | ✅ `backup_test`: 手动恢复允许回退较早版本 | ✅ `sync_import_restore`: X5 `/picadata` 无版本号恢复 |
| **自动 / 手动上传** | ✅ `webdav_backup`: put/short 失败保旧；✅ `sync_webdav`: mid-PUT TCP 断连保旧并设 `pending` | ✅ `webdav_backup`: move/409/verify/delete 失败均保旧；不完整导出拒传 | ✅ `sync_webdav`: P11 同秒并发 1 成功 1 冲突；✅ `webdav_sync`: 不删目录与外部 `.part` | ✅ `webdav_backup` & `sync_webdav`: MOVE 篡改保旧且下次恢复；DELETE 前 ETag 变更 412 保旧 | —（导出端不产生缺表包） | ✅ `webdav_backup`: 截断导出文件在 PUT 前被拒 | —（云端不含下载图） | ✅ `webdav_backup` & `sync_webdav`: 无 size/无 ETag 仍回读比对且安全跳过清理 | —（版本号为纯数字 `.picadata`） | ✅ `sync_webdav`: 时钟落后 6h 仍以 `max(now, last+1)` 递增发布 | ✅ `webdav_sync`: 旧版高版本号不阻止先合并再上传 |
| **自动 / 手动拉取** | ✅ `webdav_backup`: GET 断流报错；✅ `sync_webdav`: 无 size 分块断流报错且不拉黑健康包 | ✅ `backup_test`: 锁库合并失败阻止上传、解锁恢复；✅ `sync_download`: N9 同步不伤在途下载 | ✅ `backup_test`: 保留本地未覆盖项 | —（先落本地再整包校验） | ✅ `sync_import_restore`: N5 `emptyZip` 降级或报错 | ✅ `backup_test`: 最新坏包降级旧包并提示；全坏与空目录区分；✅ `sync_import_restore`: N8 | —（云端不含下载图） | ✅ `backup_test` & `sync_webdav`: 无 size 正常拉取并验完整 | ✅ `backup_test`: 收藏夹大小写；✅ `sync_webdav`: `comic_source` 大小写不覆写本机 | ✅ `sync_webdav`: 落后 2 天（非首次）与超前 6h 均正常合并 | ✅ `sync_import_restore`: X5 `/picadata`；✅ `webdav_sync`: 旧版删档触发重传 |
| **两台设备轮流上传** | ✅ `webdav_backup`: 离线改动设 `pending` 下次补传 | ✅ `backup_test`: 上传期间到达的远端备份事后补合并 | ✅ `sync_webdav`: P11 同秒冲突不互相覆盖 | ✅ `webdav_sync`: 同名被别机改写后保留并重新合并 | ✅ `backup_test`: 坏包保留且不影响本机上传 | ✅ `backup_test`: 坏包不删、好包续传 | —（云端不含下载图） | ✅ `webdav_backup`: 无 size/ETag 下只增不删 | ✅ `backup_test`: 两机不同大小写收藏夹互通 | ✅ `sync_webdav`: 跨 6h/2d 时钟差轮流同步无覆盖 | ✅ `sync_webdav`: 旧版删新机备份后触发 `lostUpload` 重传 |

---

## 二、9 个既有试验脚本归位映射

原有试验脚本（只读，位于 `pica-probes/sync`）全部确认已转为带失败断言的正式测试，无重复：

| 试验脚本与编号 | 正式测试位置 |
| --- | --- |
| `native_probe_test.dart` (`N1`–`N4`) | `test/backup_test.dart`（已全覆盖） |
| `extra_native_test.dart` (`N5`, `N7`, `N8`) | `test/acceptance/sync_import_restore_test.dart`（`N6` 已在 `test/backup_test.dart`） |
| `last_native_test.dart` (`N9`, `N10`) | `N9`: `test/acceptance/sync_download_test.dart`；`N10`: `test/download_resume_test.dart` + `test/acceptance/sync_download_test.dart` |
| `more_probe_test.dart` (`P11`–`P14`) | `P11`: `test/acceptance/sync_webdav_test.dart`；`P12`/`P13`: `test/webdav_backup_test.dart`；`P14`: `test/download_path_test.dart` |
| `probes_test.dart` (`P1`–`P8`) | `P1`–`P5`: `test/webdav_sync_test.dart` & `test/backup_test.dart`；`P6`–`P8`: `test/download_path_test.dart` |
| `pages_probe_test.dart` (`P9`, `P10`) | `test/download_resume_test.dart`（已全覆盖） |
| `x_cases_test.dart` (`X5`–`X9`) | `X5`: `test/acceptance/sync_import_restore_test.dart`；`X6`–`X9`: `test/backup_test.dart` |
| `x_eh_test.dart` (`X4`) | `test/archive_test.dart`（已全覆盖） |
| `x_image_test.dart` (`X1`–`X3`) | `X1`–`X2`: `test/download_resume_test.dart`；`X3`: `test/download_test.dart` |

---

## 三、出题时发现的真问题（按严重程度排序）

这是出题时的情况，行号也是当时的：正常对照组通过，下列测试失败，那时没有改 `lib/`。之后都已修复，这些测试现在必须通过。

| 严重度 | 位置 | 违反规则 | 现象与重现测试 |
| --- | --- | --- | --- |
| **P0 严重** | `lib/network/file_downloader.dart:88-90, 138` | 规则 1 | 服务器 `HEAD` 不返回 `Content-Length` 时，`_fileSize` 为 `0`，触发 `_currentBytes >= _fileSize` 直接无报错结束并留下 0 字节文件。见 `sync_download_test.dart`: `server omitting Content-Length must not silently finish with 0 bytes`。 |
| **P0 严重** | `lib/network/download.dart:367-370` | 规则 1、2 | `DownloadManager._findMissing` 只检查 `lengthSync() == 0`，不校验图片完整度（`isWholeImage`）。备份里只有前 12 字节的残缺 PNG 会通过 `checkLibrary()` 并覆盖删掉本机健康下载库。见 `sync_import_restore_test.dart`: `backup with truncated image (only first 12 bytes of PNG) must not replace healthy library`。 |
| **P1 高** | `lib/tools/io_tools.dart:789-836` | 规则 2 | `importBackup()` 先提交 `HistoryManager.mergeBackup` 与 `LocalFavoritesManager.mergeBackup`，再调用 `replaceLibrary` 和 `appdata.writeData`。若后两步失败（如 Windows 文件被锁 N7 或 `settings` 写失败），`importData()` 返回 `false` 但历史、收藏、`favoriteTags`、`blockingKeyword` 已半提交且未回滚。见 `sync_import_restore_test.dart` 的 `N7` 与 `settings write failure` 两条测试。 |
| **P1 高** | `lib/network/download.dart:709-717` | 规则 1、2 | `DownloadManager.delete()` 先执行 `_deleteFromDb(id)` 再删目录；Windows 上文件被锁导致目录删除抛错时，漫画目录仍留在磁盘成为孤儿，但数据库记录已被永久删掉。见 `sync_download_test.dart`: `failed delete of locked comic must not remove its DB entry while files stay on disk`。 |
| **P1 高** | `lib/network/file_downloader.dart:48, 305` | 规则 2（可恢复性） | 崩溃留下半截 `.download` 状态文件（如 `0-4096-`）时，`_readStatus()` 抛 `FormatException` 且不清理坏状态文件，导致后续重试永久卡死。见 `sync_download_test.dart`: `corrupted half-written .download status file does not wedge recovery permanently`。 |
| **P1 高** | `lib/network/file_downloader.dart:150-183, 200` | 规则 2 | `FileDownloader` 断流时存在两处未捕获异步异常：`task.then(...)` 派生未处理的 Future 抛出未捕获 `HttpException`；`catch` 关闭流后未取消 `Timer.periodic`，1 秒后抛 `Bad state: Cannot add event after closing`。见 `sync_download_test.dart`: `mid-transfer disconnect reports error and recovers byte-for-byte`。 |
| **P2 中** | `lib/foundation/local_favorites.dart:899-910` | 规则 2 | `LocalFavoritesManager.reorder()` 直接调用 `deleteFolder`（删 `folder_sync` + `DROP TABLE`）再重建并逐条 `addComic`，不仅非原子，而且每次排序都会永久清空网络收藏同步关联 `folder_sync`。见 `sync_import_restore_test.dart`: `LocalFavoritesManager.reorder preserves folder_sync metadata and comics`。 |
| **P2 中** | `lib/foundation/local_favorites.dart:912-928` | 规则 2 | `LocalFavoritesManager.rename()` 只更新了表名和 `folder_sync`，未更新 `folder_order`，导致改名后收藏夹排序位置重置丢失；且重名检查未做大小写折叠。见 `sync_import_restore_test.dart`: `LocalFavoritesManager.rename rejects case-only conflict and preserves folder_order`。 |

---

## 四、第二批「换设备接着看」约定与题目（`test/next/device_resume_test.dart`）

出题时没想到的情况在 `test/acceptance/device_resume_rules_test.dart`。这里的 7 条用例均基于两套独立临时数据目录（`deviceA` / `deviceB`），仅通过现有 `HistoryManager`、`LocalFavoritesManager`、`SeriesReadingData`、`Webdav.uploadData` / `Webdav.downloadData` 与 `exportDataToFile` 验证落盘 SQLite 结果。

**实现需遵守的黑盒约定：**

1. **阅读位置 `(ep, page)` 按最新操作收敛，不按页码盲目取大**：同步合并已有历史记录时，以真正更晚发生的操作为准（如 A 离线看第 8 页、B 更晚看第 3 页则停第 3 页；反之 A 更晚看第 8 页则停第 8 页）。
2. **已读章节 `readEpisode` 按并集合并**：任意一端已读的章节号在合并后都必须保留，绝不回退。
3. **跨设备时钟偏差（±6 小时）不能让旧进度盖过新进度**：建议为记录维护因果递增逻辑时钟/版本号（HLC 或每条记录 `rev`），或结合 WebDAV 响应的 HTTP `Date` 校准时钟；只要 B 是在拉取 A 的进度后继续阅读的，即便 B 本机时钟比 A 慢数小时，B 的新进度也必须被识别为更新。新时间只看现在和同一条目已知的时间（收藏按收藏夹、漫画和图源，阅读按漫画，合并系列再看同系列各册），别的条目留下的错误时间不能影响它。旧版留下的进度没有时钟记录，接着读时要晚于它原来的时间。
4. **收藏删除墓碑（tombstone）与重收藏覆盖**：删除本地收藏需记录删除标记（含逻辑时间/版本），同步时传播删除且禁止被另一端旧快照带回；删除后再次收藏同一漫画时，新的添加操作必须覆盖旧墓碑并同步留下。
5. **离线数天回归不漏合并**：已同步过的设备离线 5 天后重新上线（`firstSync == false`），必须合并期间产生的所有备份并收敛进度与删除，不能因 24 小时延迟窗口漏掉中间改动。
6. **旧版客户端与坏包兼容**：收到无新元数据的旧版备份（如 `/picadata` 或旧版 `.picadata`）时，不得覆盖本机更新的阅读进度，也不得把本机已删除的收藏带回，但其中本机缺失的新记录仍应正常合并；坏包必须报错并完整保留本机现有进度与收藏。
7. **合并系列跨设备续看**：合并系列内各分卷在 `history.db` 独立记录进度，同步后两端的单卷历史（含章/页/已读章）和 `SeriesReadingData.resume` 均需指向最新读到的分卷与页码。

出题时试跑（当时名为 `device_resume.dart`）的结果：**0 通过 / 7 失败**（全部精准失败于上述尚未实现的第二批功能，前置导入导出与损坏备份保护均正常通过）。

---

## 五、已知限制

下面这些少见，或要另外设计，目前没有处理。前三节的「通过」不包含它们。

**备份与恢复**

- 历史库恰好被另一个程序锁住时，手动导入会失败并提示，但备份里的收藏可能已经合并进来。解锁后重试即可补齐。
- 整库恢复正在交换下载目录时强行退出，下次启动不会自动换回。原来的漫画在下载目录的 `.pica-old-*` 里，新的在 `.pica-new-*` 里，要手动移回。
- 导入快结束、正在保存设置的一小段时间里，如果同时改了设置或标签，而导入随后失败，这次改动会一起被撤销。
- 只有 E-Hentai、Hitomi 和新下载的绅士漫画有可靠的总页数，少末页时能发现。绅士漫画的旧记录只有网站标的页数，可能和实际差一页，不拿来判断。这些旧记录、其他图源和有章节的漫画，只能发现中间缺页和坏图。
- 导出时只要有一个文件读不出来，整次导出就算失败，并提示是哪个文件，原来的备份不动。要先处理好那个文件才能导出。
- 漫画刚下完、正在写记录的一瞬间开始导入备份，而导入又失败，这本漫画的下载记录会丢。图片还在下载目录里，但软件里看不到，要重新下载。
- 整库导出和手动导入时，靠一个关不掉的等待窗口挡住其他操作：点窗口外面、按返回键、Esc、鼠标侧键都关不掉，标题栏的菜单也打不开。导出过程本身没有和导入、换下载目录互相加锁。

**下载**

- 封面服务器一直连不上时，整本漫画都下不下来，重试几次后报错。等封面能连上后再继续即可。封面地址是空的，或服务器明确回答没有封面时，不影响正文下载。
- 服务器不给文件大小时用单线程下载，中断后从头开始。
- 续传时靠文件大小判断是不是同一个文件，服务器换了同样大小的内容不能立即发现，压缩包要到解包校验时才会报错。
- 没有在真实的断电和磁盘写满时测试过，只模拟了写入失败。
- 取消正在写图或解压的下载后，马上关掉软件，没删完的文件夹会留在下载目录里，要手动删除。不影响其他漫画。

**整理与同步**

- 删除合并系列里的漫画后，系列名称的清理是另一步，两步之间退出会留下没有用到的名称。
- 开着同步时，删除收藏夹会立即上传，里面的漫画在其他设备同步后也会从收藏里删掉。空的收藏夹没有可同步的内容，不会触发上传。
- 收藏夹本身的改名和删除不会传到其他设备。漫画会跟着移动或删除，其他设备上留下空的旧收藏夹，要手动删除。
- 历史记录没有删除标记。在一台设备上删掉的历史，如果其他设备上还有，同步后会被带回来。
- 设备时间按上次联网时服务器的时间校准。之后手动调系统时间（或系统自动对时），到下次连上云端之前，这段时间的阅读和收藏会按旧的偏差记时间，可能偏早或偏晚几小时，和其他设备的操作比较时先后可能判错。从没连上过云端的设备，第一次连上之前也没有校准。
- 阅读器开着时自动同步，阅读模式、自动接下一章、看完后显示接着看页（自动滚动时还有滚动速度）保留这台设备的，其他设置照常套用。这几项以后也不会再从那份备份里补上。
- 收藏库或历史库被别的程序占用时最多等 2 秒（两个库都被占用时合计 4 秒），这期间界面不响应。超过后收藏不会写入，会提示失败，可以重试。
- 从旧版升级后，只把云端最近一天里由新版上传的备份重新合并一次，旧版上传的不再合并。更早的备份如果当时是由旧版同步的，里面的新进度和删除不会补上。旧版没有删除标记，升级前在本机删掉的收藏和历史记录，如果还在这些新版备份里，仍可能被带回来。
- 服务器不提供 ETag 和修改时间时不清理旧备份，同一天的备份会越积越多。
- 删除漫画时先把文件夹改名为 `.pica-del-*`，没删完的下次启动再清理。原位置又有了同名文件夹时两份都会留着，不会覆盖。恢复备份只删登记过的这类文件夹。

**性能**

- 检查备份的耗时只在电脑上用小图测过，没有在手机上用上千张真实图片测过。
