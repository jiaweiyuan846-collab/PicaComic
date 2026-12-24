using System.Diagnostics;
using System.Net;
namespace PicaHD;
static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        if (args.Length > 0) Console.SetError(new StreamWriter(Console.OpenStandardError(), new System.Text.UTF8Encoding(false)) { AutoFlush = true });
        ApplicationConfiguration.Initialize();
        try
        {
            var devices = Adapters.List();
            if (args is ["--benchmark", var input, var output, var index])
            {
                int gpu = int.Parse(index);
                Console.WriteLine($"GPU {gpu}: {devices[gpu]}");
                using var engine = new Engine(gpu);
                var image = File.ReadAllBytes(input);
                var sw = Stopwatch.StartNew();
                bool jpeg = output.EndsWith(".jpg", StringComparison.OrdinalIgnoreCase);
                var result = engine.Enhance(image, jpeg, CancellationToken.None, _ => { });
                Console.WriteLine($"{Engine.SizeOf(image)} x2, {image.Length} -> {result.Length} bytes, {sw.ElapsedMilliseconds} ms");
                using var dest = File.Open(output, FileMode.CreateNew);
                dest.Write(result);
                return 0;
            }
            if (args is ["--ui-check"])
            {
                using var form = new MainWindow(devices);
                form.ShowTicket("127.0.0.1:12345:ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefg");
                using var bitmap = new Bitmap(form.Width, form.Height);
                form.DrawToBitmap(bitmap, form.ClientRectangle);
                Console.WriteLine("Form + QR OK");
                return 0;
            }
            if (args is ["--devices"])
            {
                foreach (var pair in devices) Console.WriteLine(pair);
                foreach (var nic in Interface.Available()) Console.WriteLine($"{nic.Address} {nic.Reachable}");
                return 0;
            }
            if (args is ["--loopback", var number])
            {
                using var server = new Server(new Interface(IPAddress.Loopback, IPAddress.Parse("255.0.0.0"), "Test"), int.Parse(number), Console.Error.WriteLine);
                using var stop = new CancellationTokenSource(TimeSpan.FromMinutes(5));
                Console.WriteLine(server.Pairing);
                Console.Out.Flush();
                var running = Task.Run(() => server.Run(stop.Token));
                Console.ReadLine();
                stop.Cancel();
                running.GetAwaiter().GetResult();
                return 0;
            }

            Application.Run(new MainWindow(devices));
            return 0;
        }
        catch (Exception e)
        {
            if (args.Length > 0) Console.Error.WriteLine(e);
            else MessageBox.Show(e.Message, "无法启动");
            return 1;
        }
    }
}