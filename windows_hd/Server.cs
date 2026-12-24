using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

namespace PicaHD;

record Interface(IPAddress Address, IPAddress Mask, string Name, bool Reachable = true)
{
    public override string ToString() => $"{Address}  ·  {Name}" + (Reachable ? "" : "  ·  虚拟网卡，手机通常连不上");
    public static bool Private(IPAddress ip) => ip.GetAddressBytes() is
        [10, _, _, _] or [172, >= 16 and <= 31, _, _] or [192, 168, _, _];
    public bool Accept(IPAddress ip) => IPAddress.IsLoopback(Address) ? ip.Equals(IPAddress.Loopback) :
        Private(ip) && Address.GetAddressBytes().Zip(ip.GetAddressBytes(), (a, b) => a ^ b)
          .Zip(Mask.GetAddressBytes(), (d, m) => d & m).All(x => x == 0);
    static readonly string[] VirtualNames = ["Hyper-V", "vEthernet", "Virtual", "VMware", "TAP-", "VPN", "Tunnel", "WSL"];
    // The first entry is preselected. Virtual switches are private addresses too, but no
    // phone can reach them. A real adapter has a gateway, which is the home router.
    public static IEnumerable<Interface> Available() =>
        from nic in NetworkInterface.GetAllNetworkInterfaces()
        where nic.OperationalStatus == OperationalStatus.Up &&
            nic.NetworkInterfaceType is NetworkInterfaceType.Ethernet or NetworkInterfaceType.Wireless80211
        let ip = nic.GetIPProperties()
        let real = !VirtualNames.Any(n => (nic.Name + " " + nic.Description).Contains(n, StringComparison.OrdinalIgnoreCase))
        let gateway = ip.GatewayAddresses.Any(g => Private(g.Address))
        from addr in ip.UnicastAddresses
        where Private(addr.Address) && addr.PrefixLength >= 8
        orderby real && gateway descending, real descending
        select new Interface(addr.Address, addr.IPv4Mask, nic.Name, real);
}

// One connection per frame. No paths, filenames, model choices or commands on the wire.
sealed class Server : IDisposable
{
    readonly Interface lan;
    readonly TcpListener listener;
    readonly X509Certificate2 certificate;
    readonly byte[] secret = RandomNumberGenerator.GetBytes(16);
    readonly Engine engine;
    readonly Action<string> status;
    public string Pairing { get; }
    public Server(Interface lan, int gpu, Action<string> status)
    {
        this.lan = lan;
        this.status = status;
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var request = new CertificateRequest("CN=PicaHD", key, HashAlgorithmName.SHA256);
        var san = new SubjectAlternativeNameBuilder();
        san.AddIpAddress(lan.Address);
        request.CertificateExtensions.Add(san.Build());
        using var generated = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-5), DateTimeOffset.UtcNow.AddDays(1));
        // Schannel requires an imported user key. Dispose deletes the temporary
        // key container, with no trusted root or certificate store changes.
        var pfx = generated.Export(X509ContentType.Pfx);
        try { certificate = new X509Certificate2(pfx, (string?)null, X509KeyStorageFlags.UserKeySet); }
        finally { CryptographicOperations.ZeroMemory(pfx); }
        try { engine = new Engine(gpu); }
        catch { certificate.Dispose(); throw; }
        listener = new TcpListener(lan.Address, 0);
        try { listener.Start(4); }
        catch { Dispose(); throw; }
        int port = ((IPEndPoint)listener.LocalEndpoint).Port;
        var ticket = SHA256.HashData(certificate.RawData).Take(16).Concat(secret).ToArray();
        Pairing = $"{lan.Address}:{port}:{Convert.ToBase64String(ticket).TrimEnd('=').Replace('+', '-').Replace('/', '_')}";
    }
    public async Task Run(CancellationToken stop)
    {
        while (!stop.IsCancellationRequested)
        {
            try
            {
                using var tcp = await listener.AcceptTcpClientAsync(stop);
                if (!lan.Accept(((IPEndPoint)tcp.Client.RemoteEndPoint!).Address)) continue;
                using var ttl = CancellationTokenSource.CreateLinkedTokenSource(stop);
                ttl.CancelAfter(TimeSpan.FromSeconds(6));
                using var tls = new SslStream(tcp.GetStream());
                await tls.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
                {
                    ServerCertificate = certificate,
                    EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13
                }, ttl.Token);
                var header = new byte[56];
                await tls.ReadExactlyAsync(header, ttl.Token);
                // PHD2 returns a high quality JPEG, small enough to replace the original page.
                bool jpeg = header.AsSpan(0, 4).SequenceEqual("PHD2"u8);
                if (!jpeg && !header.AsSpan(0, 4).SequenceEqual("PHD1"u8) ||
                   !CryptographicOperations.FixedTimeEquals(header.AsSpan(4, 16), secret)) continue;
                int length = BinaryPrimitives.ReadInt32BigEndian(header.AsSpan(20));
                if (length < 0 || length > 24 * 1024 * 1024) continue;
                ttl.CancelAfter(TimeSpan.FromSeconds(60));
                var input = new byte[length];
                await tls.ReadExactlyAsync(input, ttl.Token);
                if (!SHA256.HashData(input).AsSpan().SequenceEqual(header.AsSpan(24))) continue;
                byte[] output = [];
                var sw = Stopwatch.StartNew();
                if (length != 0)
                {
                    int last = -1;
                    output = engine.Enhance(input, jpeg, ttl.Token, p =>
                    {
                        if (tcp.Client.Poll(0, SelectMode.SelectRead) && tcp.Available == 0) ttl.Cancel();
                        if (p / 5 != last) { status($"正在增强  ·  {p}%"); last = p / 5; }
                    });
                    if (output.Length > 96 * 1024 * 1024) continue;
                }
                var response = new byte[36];
                BinaryPrimitives.WriteInt32BigEndian(response, output.Length);
                SHA256.HashData(output).CopyTo(response, 4);
                await tls.WriteAsync(response, ttl.Token);
                if (length != 0) await tls.WriteAsync(output, ttl.Token);
                status(length == 0 ? "已配对 · 等待页面" : $"已回传 {output.Length / 1024} KiB  ·  {sw.ElapsedMilliseconds} ms");
            }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { break; }
            catch (Exception e) { status($"请求未完成 · {e.GetType().Name} · 继续等待"); }
        }
    }
    public void Dispose()
    {
        listener.Stop();
        engine.Dispose();
        certificate.Dispose();
        CryptographicOperations.ZeroMemory(secret);
    }
}