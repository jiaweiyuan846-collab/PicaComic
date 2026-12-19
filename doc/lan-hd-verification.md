# Pica HD 本地验收记录

基线 e4e698d6。Windows x64、.NET SDK 8.0.428、RTX 5070 Ti 16 GB、驱动 621.01。仅使用本机回环、自造图和临时目录。没有打开真实书库，没有修改驱动、防火墙或启动项。

- 对官方 v0.2.5.0 Windows 发行包计算 SHA-256，并在转换时再次核对模型文件。旧 Vulkan CLI 试跑未完成，系统日志同期出现 nvlddmkm 153 和异常重启，无法据此判断因果。此后改用 DirectML，交付包不含 Vulkan CLI。8 个 NuGet 包签名通过 dotnet nuget verify --all 检查，吊销检查使用离线缓存。
- dotnet restore --locked-mode 与 Release 自包含发布成功。验证 ZIP 的 496 个条目 CRC 及 495 份文件的清单摘要后，从解压目录实际运行。--devices 枚举到 RTX 5070 Ti 与 AMD Radeon(TM) Graphics。--ui-check 通过，包含窗体及测试二维码的内存绘制，未做真实手机扫码。
- GPU 0，DirectML，禁用 CPU 推理回退。自造 720×1024 PNG（线条、椭圆和文字）输出 1440×2048。首次开发版测得 227 ms，最终解压版独立运行单页 437 ms，均为模型初始化后的单次处理耗时，含解码和编码。小图 64×80 输出 128×160。此为单机样例，不能推算真实 Wi-Fi 延迟或漫画细节质量。
- 解压版与 Flutter 客户端完成 TLS 回环配对。两个下载目录分别放入一页，首本成功后尝试已停止的服务，确认连接失败并保留首本。重试复用首本，回传第二本，整次续传 314 ms，含校验与保存。关闭请求接口后可直接读取副本。
- 指定 PICA_HD_EXE 和 PICA_HD_SAMPLE 后，flutter test --no-pub -r expanded 全部 19 项通过。覆盖错误指纹、错误凭据、非法地址、异常图和超大尺寸拒绝、目录越界、低空间、损坏缓存、原图保护、缓存淘汰和清理、预取顺序、跳页丢弃与离线回退，以及旧搜索和查重用例。
- flutter analyze --no-pub --no-fatal-infos --no-fatal-warnings 返回 0。错误 0，警告 27，提示 211。与基线相比新增一条 Flutter Material 导入弃用提示。
- 未验证实际 iPhone / iPad 安装、相机权限及扫码、真实网卡连接、非 NVIDIA 显卡、真实在线来源、长时间批量运行、真机空间不足及后台切换。iOS 编译结果另见对应 Actions 记录。
