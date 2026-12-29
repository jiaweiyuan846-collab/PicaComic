import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../network/download.dart';
import '../tools/keep_screen_on.dart';
import 'client.dart';
import 'library.dart';

class HdPanel extends StatefulWidget {
  final List<String> books;
  const HdPanel({super.key, this.books = const []});
  @override
  State<HdPanel> createState() => _HdPanelState();
}

class _HdPanelState extends State<HdPanel> with WidgetsBindingObserver {
  final input = TextEditingController();
  HdCancel? active;
  int done = 0, total = 0, reused = 0, cache = 0, offline = 0, limit = 256;
  String message = '';

  /// Overwrite the downloaded pages instead of storing separate copies.
  bool replace = true;
  static const _replaceKey = 'hd.replaceOriginal';
  bool get busy => active != null;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    sizes();
    SharedPreferences.getInstance().then((prefs) {
      if (mounted) setState(() => replace = prefs.getBool(_replaceKey) ?? true);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    active?.cancel();
    input.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      active?.cancel();
    }
  }

  Future<void> sizes() async {
    try {
      final lib = await HdLibrary.local;
      final a = await lib.size(lib.cache);
      int b = 0;
      if (widget.books.isEmpty) {
        b = await lib.size(lib.base);
      } else {
        for (final id in widget.books) {
          b += await lib.size(lib.folder(id));
        }
      }
      if (mounted) {
        setState(() {
          cache = a;
          offline = b;
          limit = lib.limit ~/ mib;
        });
      }
    } catch (_) {
      if (mounted) setState(() => message = '无法统计已用空间');
    }
  }

  Future<void> run(Future<void> Function(HdCancel) task) async {
    if (busy) return;
    final c = HdCancel();
    setState(() {
      active = c;
      message = '处理中…';
    });
    try {
      await task(c);
    } catch (e) {
      message = c.stopped
          ? '已停止，已完成页面保留'
          : e is HdError
              ? e.message
              : '未完成（${e.runtimeType}），请检查配对、网络或空间后重试';
    } finally {
      if (mounted) {
        setState(() => active = null);
        await sizes();
      }
    }
  }

  Future<void> pair(HdCancel c) async {
    final client = HdClient.parse(input.text);
    await client.ping(c);
    c.check();
    HdSession.paired = client;
    input.clear();
    message = '配对成功 · 本次应用会话有效';
  }

  Future<void> batch(HdCancel c) async {
    final client = HdSession.paired!;
    final dm = DownloadManager();
    if (dm.downloading.isNotEmpty || dm.isDownloading) {
      throw const HdError('请等待下载队列完成');
    }
    final root = dm.path!;
    final folders = {for (final id in widget.books) id: dm.getDirectory(id)};
    final current = dm.captureBooks(root, folders);
    final finish = replace ? dm.preparePagesReplaced(folders.keys) : null;
    final lib = await HdLibrary.local;
    if (dm.path != root) throw const HdError('下载目录已更改');
    if (HdSession.batchActive) throw const HdError('已有批量任务');
    HdSession.batchActive = true;
    // The batch stops when the system locks the screen.
    setKeepScreenOn();
    try {
      done = total = reused = 0;
      await lib.batch(
          root,
          folders,
          client.enhance,
          c, (n, t, r, s) {
        if (mounted) {
          setState(() {
            done = n;
            total = t;
            reused = r;
            message = s;
          });
        }
      }, replace: replace, current: current);
    } finally {
      cancelKeepScreenOn();
      try {
        // Also after a cancelled batch, its finished pages are already replaced.
        await finish?.call();
      } finally {
        HdSession.batchActive = false;
      }
    }
  }

  Future<void> remove(bool saved) async {
    final scope = saved
        ? (widget.books.isEmpty
            ? '全部离线高清副本'
            : '所选 ${widget.books.length} 本的离线高清副本')
        : '阅读缓存';
    final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
              title: Text('清除$scope？'),
              content: const Text('只清理增强文件，原图、收藏和阅读进度保持不变。'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('确认清除')),
              ],
            ));
    if (!mounted || confirm != true) return;
    await run((c) async {
      final lib = await HdLibrary.local;
      if (saved && widget.books.isNotEmpty) {
        for (final id in widget.books) {
          c.check();
          await lib.clear(lib.folder(id));
        }
      } else {
        await lib.clear(saved ? lib.base : lib.cache);
      }
      message = '清理完成';
    });
  }

  String size(int n) => '${(n / mib).toStringAsFixed(1)} MiB';
  @override
  Widget build(BuildContext context) {
    final client = HdSession.paired;
    return Scaffold(
        appBar: AppBar(title: const Text('电脑超分 · HD')),
        body: SafeArea(
            child: ListView(padding: const EdgeInsets.all(18), children: [
          Text(client == null ? '尚未配对' : '已配对 · ${client.address.address}',
              style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          const Text('同一可信局域网下，在电脑启动 Pica HD。仅在开启 HD 或批量增强时将页面发给配对电脑。'),
          const SizedBox(height: 14),
          OutlinedButton.icon(
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('扫描电脑配对码'),
            onPressed: busy
                ? null
                : () async {
                    String? code;
                    try {
                      code = await const MethodChannel('pica/hd')
                          .invokeMethod<String>('scan');
                    } catch (_) {}
                    if (!mounted) return;
                    if (code == null) {
                      setState(() => message = '未扫码或不支持，允许相机访问或手动粘贴');
                      return;
                    }
                    input.text = code;
                    await run(pair);
                  },
          ),
          const SizedBox(height: 10),
          TextField(
              controller: input,
              enabled: !busy,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                  labelText: '粘贴或输入整行配对码', border: OutlineInputBorder())),
          Row(children: [
            TextButton(
                onPressed: busy ? null : () => run(pair),
                child: const Text('验证并配对')),
            if (client != null)
              TextButton(
                  onPressed: busy
                      ? null
                      : () => setState(() {
                            HdSession.paired = null;
                            message = '已断开';
                          }),
                  child: const Text('断开')),
          ]),
          const Divider(),
          if (widget.books.isEmpty)
            const Text('长按「已下载」中的漫画，可多选，然后点「更多 → 电脑超分」。阅读器顶部点 HD 可切换原图和增强图。')
          else ...[
            Text('整本增强 · 已选 ${widget.books.length} 本',
                style: Theme.of(context).textTheme.titleMedium),
            const Text('只处理已下载章节。请保持本页在前台，离开或进入后台会停止。再次选择同一批漫画会跳过已完成的页。'),
            SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('完成后直接替换原图'),
                subtitle: Text(replace
                    ? '每页校验通过后才覆盖，原图不保留且无法恢复'
                    : '原图保留，高清副本单独存放，会多占空间'),
                value: replace,
                onChanged: busy
                    ? null
                    : (v) async {
                        setState(() => replace = v);
                        (await SharedPreferences.getInstance())
                            .setBool(_replaceKey, v);
                      }),
            FilledButton.icon(
                icon: const Icon(Icons.auto_awesome_outlined),
                onPressed: busy || client == null ? null : () => run(batch),
                label: const Text('开始 / 继续 / 重试')),
          ],
          const SizedBox(height: 14),
          if (busy || total > 0)
            LinearProgressIndicator(value: total == 0 ? null : done / total),
          if (total > 0) Text('已检查 $done / $total 页 · 其中 $reused 页无需重新处理'),
          Text(message,
              style: TextStyle(color: Theme.of(context).colorScheme.primary)),
          if (busy)
            TextButton(onPressed: active?.cancel, child: const Text('取消')),
          const Divider(height: 32),
          Text('存储管理', style: Theme.of(context).textTheme.titleMedium),
          ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(widget.books.isEmpty ? '全部离线副本' : '所选离线副本'),
              subtitle: Text(size(offline)),
              trailing: TextButton(
                  onPressed: busy || offline == 0 ? null : () => remove(true),
                  child: const Text('清除'))),
          ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('阅读缓存'),
              subtitle: Text(size(cache)),
              trailing: TextButton(
                  onPressed: busy || cache == 0 ? null : () => remove(false),
                  child: const Text('清除'))),
          Row(children: [
            const Text('本次缓存上限  '),
            DropdownButton<int>(
                value: limit,
                items: [
                  for (final n in [128, 256, 512, 1024])
                    DropdownMenuItem(value: n, child: Text('$n MiB'))
                ],
                onChanged: busy
                    ? null
                    : (n) => run((c) async {
                          final lib = await HdLibrary.local;
                          lib.limit = n! * mib;
                          await lib.trim();
                          message = '缓存上限已更新';
                        }))
          ]),
          const Text('离线副本独立保留，删除原下载不会自动删除副本。回收站不包含增强文件。'),
        ])));
  }
}
