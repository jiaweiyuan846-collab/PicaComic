# Pica HD Windows x64

## 来源、许可与完整性

- 使用 [Real-ESRGAN v0.2.5.0](https://github.com/xinntao/Real-ESRGAN/releases/tag/v0.2.5.0) 的 [官方 Windows ZIP](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesrgan-ncnn-vulkan-20220424-windows.zip) 中的 realesr-animevideov3-x2.bin 与 .param。上游仓库许可为 [BSD 3-Clause](https://github.com/xinntao/Real-ESRGAN/blob/v0.2.5.0/LICENSE)，[NCNN 转换项目为 MIT](https://github.com/xinntao/Real-ESRGAN-ncnn-vulkan/blob/master/LICENSE)。压缩包内未单列权重许可，未取得单独商业授权。便携包只含转换模型，不附带旧版 Vulkan EXE、示例、调试 DLL 或 ncnn 运行库。
- 发行资产未公布独立签名或 GitHub 摘要。以下是从官方 HTTPS 发行资产取得文件后的本地 SHA-256，作为后续复现和篡改检查的基准。convert.py 逐项校验 ZIP、参数与权重，Engine.cs 启动前校验生成模型。
- ZIP  abc02804e17982a3be33675e4d471e91ea374e65b70167abc09e31acb412802d
- BIN  548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d
- PARAM  b88ff4f00ebf019a7fdac17fdd45a7fd3665d37509efc5baf2e4da2e24420a04
- ONNX  198471de2889bc1b7a382fca601725470108b6ca23fa709252dc1b2e4325b413
- Windows 运行时为 .NET 8.0.34，ONNX Runtime DirectML 1.24.4、QRCoder 1.7.0 使用 MIT 许可，Microsoft.AI.DirectML 1.15.4 使用 Microsoft DirectML 条款，随 Windows 应用分发。NuGet 依赖版本和包内容散列见 packages.lock.json。各组件原始许可、第三方与隐私声明见压缩包内 licenses。微软隐私声明 https://privacy.microsoft.com/privacystatement
- 编译用 Python 3.12、numpy 2.5.5、onnx 1.19.1 不随包分发。VC++ x64 运行库由系统提供。

## 复现

在 Windows x64 安装 .NET 8 SDK 8.0.428，使用上述 Python 环境。在仓库根目录执行以下命令，下载的官方模型发行包放在工作树外。不要运行 ZIP 内的旧推理程序。

    python windows_hd/convert.py <官方ZIP路径>
    dotnet restore windows_hd --locked-mode
    dotnet publish windows_hd -c Release --no-restore -o <新发布目录>
    python windows_hd/package.py <新发布目录> <许可目录> <新ZIP路径>

许可目录需要以下原始文件，package.py 校验 SHA-256。使用默认用户 NuGet 缓存。

- Real-ESRGAN.txt  https://raw.githubusercontent.com/xinntao/Real-ESRGAN/v0.2.5.0/LICENSE
- Real-ESRGAN-ncnn-vulkan.txt  https://raw.githubusercontent.com/xinntao/Real-ESRGAN-ncnn-vulkan/master/LICENSE
- QRCoder.txt  https://raw.githubusercontent.com/Shane32/QRCoder/2dc55ee03cb9abf66ffed7d683cbcce0a141b124/LICENSE.txt

## 本地测试

PicaHD.exe --devices 枚举 DXGI 适配器和可选网卡，True 表示带网关的实际网卡。--ui-check 在内存中绘制主窗体和测试二维码，不监听。--benchmark 输入.png 新输出.png 0 在所选显卡运行基准，输出文件以 .jpg 结尾时保存 JPEG，拒绝覆盖已有文件。--loopback 0 只供测试通过标准管道启动，绑定 127.0.0.1 随机端口，关闭输入结束。

设置 PICA_HD_EXE 为发布程序绝对路径，PICA_HD_SAMPLE 为包含自造 tiny.png（64×80）和 sample.png（720×1024）的目录，再运行 flutter test --no-pub。未设置 PICA_HD_EXE 时仅跳过需要 Windows GPU 的集成用例。