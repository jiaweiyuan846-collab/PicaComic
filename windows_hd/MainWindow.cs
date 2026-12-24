using QRCoder;
namespace PicaHD;
sealed class MainWindow : Form
{
    readonly ComboBox network = new() { DropDownStyle = ComboBoxStyle.DropDownList };
    readonly ComboBox gpu = new() { DropDownStyle = ComboBoxStyle.DropDownList };
    readonly Button start = new() { Text = "启动并生成配对码", Height = 40 };
    readonly Button copy = new() { Text = "复制配对码", Enabled = false };
    readonly TextBox ticket = new() { ReadOnly = true, ShortcutsEnabled = true };
    readonly Label state = new() { Text = "未启动 · 仅在本机内存中处理图片" };
    readonly PictureBox qr = new() { SizeMode = PictureBoxSizeMode.Zoom, Dock = DockStyle.Fill };
    readonly ProgressBar progress = new() { Height = 5 };
    CancellationTokenSource? active;
    bool closing;
    public MainWindow(Dictionary<int, string> devices)
    {
        Text = "Pica HD   ·   局域网超分";
        Font = new Font("Microsoft YaHei UI", 10);
        AutoScaleMode = AutoScaleMode.Dpi;
        ClientSize = new Size(840, 480);
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        BackColor = Color.White;
        var panel = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1, Padding = new Padding(24, 16, 24, 16) };
        var split = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 1 };
        split.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 74));
        split.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 26));
        split.Controls.Add(panel, 0, 0);
        split.Controls.Add(qr, 1, 0);
        Controls.Add(split);
        void Add(Control control, int height)
        {
            panel.RowStyles.Add(new RowStyle(SizeType.Absolute, height));
            control.Dock = DockStyle.Fill;
            panel.Controls.Add(control);
        }
        Add(new Label { Text = "Pica HD   /   动漫增强 2×", Font = new Font(Font.FontFamily, 17, FontStyle.Bold) }, 48);
        Add(new Label { Text = "选择与手机同网段的本机地址，仅在可信的家庭网络启动。" }, 30);
        Add(network, 40);
        Add(gpu, 40);
        start.BackColor = Color.FromArgb(38, 85, 170);
        start.ForeColor = Color.White;
        start.FlatStyle = FlatStyle.Flat;
        Add(start, 48);
        Add(new Label { Text = "在「已下载 → 更多 → 电脑超分」扫码或粘贴密钥，请勿公开。", TextAlign = ContentAlignment.MiddleLeft }, 45);
        Add(ticket, 38);
        Add(copy, 38);
        Add(state, 38);
        Add(progress, 12);
        Add(new Label { Text = "停止或退出即撤销配对。不会修改防火墙或自动启动。" }, 35);
        foreach (var nic in Interface.Available()) network.Items.Add(nic);
        if (network.Items.Count > 0) network.SelectedIndex = 0;
        gpu.DisplayMember = "Value";
        foreach (var pair in devices) gpu.Items.Add(pair);
        if (gpu.Items.Count > 0) gpu.SelectedIndex = 0;
        if (network.Items.Count == 0 || gpu.Items.Count == 0)
        {
            state.Text = "未找到私网地址或显卡，请连接局域网后重开。";
            start.Enabled = false;
        }
        start.Click += async (_, _) => await Toggle();
        copy.Click += (_, _) => { try { Clipboard.SetText(ticket.Text); } catch { state.Text = "请手动复制配对码"; } };
        FormClosing += (_, e) => { if (active != null) { e.Cancel = true; closing = true; active.Cancel(); } };
    }
    internal void ShowTicket(string value)
    {
        ticket.Text = value;
        using var data = QRCodeGenerator.GenerateQrCode(ticket.Text, QRCodeGenerator.ECCLevel.M);
        using var code = new QRCode(data);
        qr.Image = code.GetGraphic(6);
    }
    async Task Toggle()
    {
        if (active != null)
        {
            start.Enabled = false; active.Cancel(); return;
        }
        var nic = (Interface)network.SelectedItem!;
        if (!nic.Reachable && MessageBox.Show(this,
            $"{nic.Address} 属于虚拟网卡，手机通常连不上。\n仍要使用这个地址吗？", "Pica HD",
            MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.Yes) return;
        int index = ((KeyValuePair<int, string>)gpu.SelectedItem!).Key;
        using var cts = new CancellationTokenSource();
        active = cts;
        network.Enabled = gpu.Enabled = false;
        start.Text = "停止并撤销配对";
        state.Text = "正在加载 DirectML…";
        void Status(string text) => BeginInvoke(() =>
        {
            state.Text = text;
            progress.Value = int.TryParse(text.Split(' ').Last().TrimEnd('%'), out int n) ? n : 0;
        });
        try
        {
            using var server = await Task.Run(() => new Server(nic, index, Status));
            ShowTicket(server.Pairing);
            copy.Enabled = true;
            state.Text = $"等待手机连接 · {nic.Address} · Real-ESRGAN / DirectML";
            await Task.Run(() => server.Run(cts.Token));
            state.Text = "已停止 · 配对码失效";
        }
        catch (Exception e) { state.Text = $"启动失败 · {e.Message}"; }
        finally
        {
            qr.Image?.Dispose(); qr.Image = null;
            ticket.Clear(); copy.Enabled = false; active = null;
            network.Enabled = gpu.Enabled = start.Enabled = true;
            start.Text = "启动并生成配对码"; progress.Value = 0;
            if (closing) Close();
        }
    }
}