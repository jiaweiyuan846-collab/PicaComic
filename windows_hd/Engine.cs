using System.Buffers.Binary;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.ML.OnnxRuntime;
using Microsoft.ML.OnnxRuntime.Tensors;

namespace PicaHD;

sealed class Engine : IDisposable
{
    private readonly InferenceSession session;
    const int Side = 128, Margin = 20, Core = Side - 2 * Margin;
    public Engine(int gpu)
    {
        var model = File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "anime2.onnx"));
        if (Convert.ToHexString(SHA256.HashData(model)) != "198471DE2889BC1B7A382FCA601725470108B6CA23FA709252DC1B2E4325B413")
            throw new InvalidDataException("模型校验失败");
        OrtEnv.Instance().DisableTelemetryEvents();
        using var options = new SessionOptions
        {
            EnableMemoryPattern = false,
            ExecutionMode = ExecutionMode.ORT_SEQUENTIAL,
            GraphOptimizationLevel = GraphOptimizationLevel.ORT_ENABLE_BASIC
        };
        options.AppendExecutionProvider_DML(gpu);
        options.AddSessionConfigEntry("session.disable_cpu_ep_fallback", "1");
        session = new InferenceSession(model, options);
    }
    public void Dispose() => session.Dispose();

    public static (int w, int h) SizeOf(byte[] png)
    {
        if (png.Length < 33 || png.Length > 24 * 1024 * 1024 ||
            !png.AsSpan(0, 16).SequenceEqual(Convert.FromHexString("89504E470D0A1A0A0000000D49484452")))
            throw new InvalidDataException("仅支持 PNG 帧");
        var w = BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(16));
        var h = BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(20));
        if (w < 1 || h < 1 || w > 4096 || h > 4096 || (long)w * h > 6000000)
            throw new InvalidDataException("图像尺寸超过限制");
        return (w, h);
    }

    // 18 convolutions have radius 18. Crop a 20-pixel context on all sides.
    public byte[] Enhance(byte[] png, bool jpeg, CancellationToken token, Action<int> progress)
    {
        var (w, h) = SizeOf(png);
        using var stream = new MemoryStream(png, false);
        using var image = Image.FromStream(stream, false, true);
        if (image.Width != w || image.Height != h) throw new InvalidDataException();
        using var src = new Bitmap(w, h, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(src))
        {
            g.Clear(Color.White);
            g.DrawImageUnscaled(image, 0, 0);
        }
        var rgb = new byte[w * h * 4];
        var srcData = src.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, src.PixelFormat);
        try { Marshal.Copy(srcData.Scan0, rgb, 0, rgb.Length); }
        finally { src.UnlockBits(srcData); }
        var result = new byte[w * h * 16];
        var tensor = new DenseTensor<float>(new[] { 1, 3, Side, Side });
        var inputs = new[] { NamedOnnxValue.CreateFromTensor("rgb", tensor) };
        var total = ((w + Core - 1) / Core) * ((h + Core - 1) / Core);
        int done = 0;
        for (int top = 0; top < h; top += Core)
            for (int left = 0; left < w; left += Core)
            {
                token.ThrowIfCancellationRequested();
                var t = tensor.Buffer.Span;
                for (int y = 0; y < Side; y++)
                    for (int x = 0; x < Side; x++)
                    {
                        int at = 4 * (w * Math.Clamp(top + y - Margin, 0, h - 1) + Math.Clamp(left + x - Margin, 0, w - 1));
                        for (int c = 0; c < 3; c++) t[c * Side * Side + y * Side + x] = rgb[at + 2 - c] / 255f;
                    }
                using var output = session.Run(inputs);
                var detail = ((DenseTensor<float>)output.First().AsTensor<float>()).Buffer.Span;
                for (int y = 0; y < 2 * Math.Min(Core, h - top); y++)
                    for (int x = 0; x < 2 * Math.Min(Core, w - left); x++)
                    {
                        int dst = 4 * ((2 * top + y) * 2 * w + 2 * left + x);
                        int at = 4 * ((top + y / 2) * w + left + x / 2);
                        for (int c = 0; c < 3; c++)
                        {
                            var residual = detail[c * Side * Side * 4 + (y + Margin * 2) * 2 * Side + x + Margin * 2];
                            if (!float.IsFinite(residual)) throw new InvalidDataException("模型输出异常");
                            result[dst + 2 - c] = (byte)Math.Clamp((int)MathF.Round(rgb[at + 2 - c] + 255f * residual), 0, 255);
                        }
                        result[dst + 3] = 255;
                    }
                progress(++done * 100 / total);
            }
        token.ThrowIfCancellationRequested();
        using var dstImage = new Bitmap(2 * w, 2 * h, PixelFormat.Format32bppArgb);
        var data = dstImage.LockBits(new Rectangle(0, 0, 2 * w, 2 * h), ImageLockMode.WriteOnly, dstImage.PixelFormat);
        try { Marshal.Copy(result, 0, data.Scan0, result.Length); }
        finally { dstImage.UnlockBits(data); }
        using var encoded = new MemoryStream();
        if (jpeg)
        {
            using var quality = new EncoderParameters(1);
            quality.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 95L);
            using var opaque = dstImage.Clone(new Rectangle(0, 0, 2 * w, 2 * h), PixelFormat.Format24bppRgb);
            opaque.Save(encoded, ImageCodecInfo.GetImageEncoders().First(c => c.FormatID == ImageFormat.Jpeg.Guid), quality);
        }
        else dstImage.Save(encoded, ImageFormat.Png);
        return encoded.ToArray();
    }
}

static class Adapters
{
    [DllImport("dxgi.dll")]
    static extern int CreateDXGIFactory1(in Guid iid, out IntPtr factory);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int EnumAdapter(IntPtr self, uint index, out IntPtr adapter);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate int Describe(IntPtr self, IntPtr desc);
    static T Method<T>(IntPtr com, int slot) where T : Delegate =>
        Marshal.GetDelegateForFunctionPointer<T>(Marshal.ReadIntPtr(Marshal.ReadIntPtr(com), slot * IntPtr.Size));
    public static Dictionary<int, string> List()
    {
        var devices = new Dictionary<int, string>();
        Marshal.ThrowExceptionForHR(CreateDXGIFactory1(new Guid("770aae78-f26f-4dba-a829-253c83d1b387"), out var factory));
        var desc = Marshal.AllocHGlobal(512);
        try
        {
            var get = Method<EnumAdapter>(factory, 12);
            for (uint i = 0; get(factory, i, out var adapter) == 0; i++)
            {
                try
                {
                    if (Method<Describe>(adapter, 10)(adapter, desc) == 0 && (Marshal.ReadInt32(desc, 304) & 2) == 0)
                        devices.Add((int)i, Marshal.PtrToStringUni(desc)!);
                }
                finally { Marshal.Release(adapter); }
            }
        }
        finally { Marshal.FreeHGlobal(desc); Marshal.Release(factory); }
        return devices;
    }
}