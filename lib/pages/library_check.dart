import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import '../library/fingerprint.dart';
import '../library/scan.dart';
import '../network/download.dart';

String _size(int bytes) => '${(bytes / 1048576).toStringAsFixed(2)} MiB';
String _label(Volume v) =>
    '${v.source} · ${v.language} · ${v.title}\n${v.pages.length} 页 · ${_size(v.bytes)}';

class LibraryCheck extends StatefulWidget {
  const LibraryCheck({super.key});
  @override
  State<LibraryCheck> createState() => _LibraryCheckState();
}

class _LibraryCheckState extends State<LibraryCheck> {
  final dm = DownloadManager();
  late final bin = dm.recycleBin;
  final pairs = <Comparison>[];
  final issues = <String>[];
  StreamSubscription<ScanUpdate>? subscription;
  int generation = 0;
  bool running = false, checking = false;
  String status = '仅在本机分析下载目录。首次扫描较慢，后续复用未变页的指纹。';
  void stop() {
    generation++;
    subscription?.cancel();
    subscription = null;
    running = false;
    checking = false;
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }

  Future<void> scan() async {
    stop();
    final ticket = generation;
    setState(() {
      running = true;
      pairs.clear();
      issues.clear();
      status = '读取下载列表…';
    });
    try {
      final total = dm.total;
      final books = <BookInput>[];
      for (int i = 0; i < total; i += 64) {
        books.addAll(dm.libraryBooks(limit: 64, offset: i));
        await Future<void>.delayed(Duration.zero);
        if (ticket != generation) return;
      }
      String? cache;
      try {
        cache = '${(await getTemporaryDirectory()).path}/pica-prints-v1';
      } catch (_) {}
      if (ticket != generation) return;
      if (books.length < total) issues.add('${total - books.length} 项记录无法解析');
      status = '准备扫描 ${books.length} 本';
      subscription = scanLibrary(bin.root, books, cache).listen(
          (u) {
            setState(() {
              pairs.addAll(u.matches);
              if (u.issue != null) issues.add(u.issue!);
              status =
                  '${u.books}/${books.length} 本 · ${u.pages} 页 · 已统计 ${_size(u.bytes)}';
            });
          },
          onError: (_) => error(),
          cancelOnError: true,
          onDone: () {
            setState(() {
              running = false;
              status = '完成 · $status';
              pairs.sort((a, b) => b.ratio.compareTo(a.ratio));
            });
          });
    } catch (_) {
      if (mounted) error();
    }
  }

  void error() {
    stop();
    setState(() => status = '操作未完成，请检查文件、下载队列及原目录是否被占用。');
  }

  void changed(String message) {
    dm.libraryChanged();
    setState(() {
      pairs.clear();
      status = '$message · 请重新扫描';
      checking = false;
    });
  }

  Future<void> inspect(Comparison c) async {
    final keep = await Navigator.push<Volume>(
        context, MaterialPageRoute(builder: (_) => _ComparePage(bin.root, c)));
    if (keep == null || !mounted) return;
    final other = keep == c.a ? c.b : c.a;
    final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
              title: const Text('确认移入回收站？'),
              content: SingleChildScrollView(
                  child: Text(
                      '保留\n${_label(keep)}\n\n移入回收站\n${_label(other)}\n\n仅比较本地正文，封面、章节及收藏可能不同。保留原收藏、标签和进度，不跨来源迁移。回收站仍占空间，可撤销。')),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('复核并移入')),
              ],
            ));
    if (!mounted || ok != true) return;
    setState(() {
      checking = true;
      status = '重新读取并核对文件…';
    });
    BookInput input(Volume v) => (
          id: v.id,
          title: v.title,
          source: v.source,
          language: v.language,
          directory: v.directory
        );
    Comparison? verified;
    subscription =
        scanLibrary(bin.root, [input(keep), input(other)], null).listen(
            (u) {
              verified = u.matches.firstOrNull ?? verified;
            },
            onError: (_) => error(),
            cancelOnError: true,
            onDone: () {
              try {
                final match = verified;
                if (match == null || !match.identical) throw StateError('内容变化');
                bin.move(match.a, match.b);
                changed('已移入回收站，可在下方撤销');
              } catch (_) {
                error();
              }
            });
  }

  Future<void> purge(int token, String title, int bytes) async {
    final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
              title: const Text('永久删除此副本？'),
              content: Text(
                  '$title\n将删除此副本的正文、封面和下载记录，预计释放 ${_size(bytes)}。此操作无法撤销。'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('复核并永久删除')),
              ],
            ));
    if (!mounted || yes != true) return;
    final ticket = generation;
    setState(() {
      checking = true;
      status = '核对保留版本与回收站文件…';
    });
    try {
      await bin.purge(token, () => ticket == generation);
      if (ticket == generation) changed('已清理 ${_size(bytes)}');
    } catch (_) {
      if (ticket == generation) error();
    }
  }

  @override
  Widget build(BuildContext context) {
    final trash = bin.entries;
    final busy = running || checking;
    return Scaffold(
        appBar: AppBar(title: const Text('本地查重')),
        body: SafeArea(
            child: Column(children: [
          Padding(
              padding: const EdgeInsets.all(12),
              child: Row(children: [
                Expanded(child: Text(status)),
                if (busy)
                  TextButton(
                      onPressed: () => setState(() {
                            stop();
                            status = '已取消 · 未移除文件';
                          }),
                      child: const Text('取消'))
                else
                  FilledButton(onPressed: scan, child: const Text('开始扫描')),
              ])),
          if (busy) const LinearProgressIndicator(),
          Expanded(
              child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: pairs.length + 2,
            itemBuilder: (ctx, i) {
              if (i == 0) {
                return Column(children: [
                  ExpansionTile(
                      title: Text('回收站 · ${trash.length} 本'),
                      initiallyExpanded: trash.isNotEmpty,
                      key: ValueKey(trash.length),
                      children: [
                        for (final r in trash)
                          ListTile(
                            title: Text(r['title']),
                            subtitle: Text(
                                '${r["directory"]} · ${_size(r["bytes"])}'),
                            leading: IconButton(
                                tooltip: '永久删除',
                                onPressed: busy
                                    ? null
                                    : () => purge(
                                        r['token'], r['title'], r['bytes']),
                                icon:
                                    const Icon(Icons.delete_forever_outlined)),
                            trailing: TextButton(
                                onPressed: busy
                                    ? null
                                    : () {
                                        try {
                                          bin.undo(r['token']);
                                          changed('已恢复原下载');
                                        } catch (_) {
                                          error();
                                        }
                                      },
                                child: const Text('撤销')),
                          )
                      ]),
                  if (issues.isNotEmpty)
                    ExpansionTile(
                        title: Text('异常 · ${issues.length} 项'),
                        children: [
                          for (final text in issues) ListTile(title: Text(text))
                        ]),
                  ListTile(
                      title: Text('疑似重复 · ${pairs.length} 对'),
                      subtitle: const Text('仅建议，不自动删除。相似度包含相同页，语言按标签推测。')),
                ]);
              }
              if (i > pairs.length) return const SizedBox(height: 24);
              final c = pairs[i - 1];
              return Card(
                  child: ListTile(
                enabled: !busy,
                onTap: () => inspect(c),
                title: Text('${c.kind} · ${(c.ratio * 100).round()}%'),
                subtitle: Text(
                    '${_label(c.a)}\n${_label(c.b)}\n相同 ${c.exact} · 相似 ${c.near - c.exact} · 共 ${_size(c.a.bytes + c.b.bytes)}'),
                trailing: const Icon(Icons.chevron_right),
              ));
            },
          )),
        ])));
  }
}

class _ComparePage extends StatelessWidget {
  final String root;
  final Comparison pair;
  const _ComparePage(this.root, this.pair);
  @override
  Widget build(BuildContext context) {
    final a = pair.a, b = pair.b;
    final lines = align(a.pages, b.pages);
    Widget side(Volume v, int? index) {
      if (index == null) {
        return const Expanded(child: Center(child: Text('无对应页')));
      }
      final p = v.pages[index];
      final file = File('$root/${v.directory}/${p.path}');
      return Expanded(
          child: Column(children: [
        Text('第 ${index + 1} 页 · ${p.width}×${p.height}'),
        if (p.valid)
          GestureDetector(
            onTap: () => showDialog<void>(
                context: context,
                builder: (_) => Dialog.fullscreen(
                        child: Scaffold(
                      appBar: AppBar(title: Text('${v.source} · ${index + 1}')),
                      body: Center(
                          child: InteractiveViewer(
                              maxScale: 6,
                              child: Image.file(file,
                                  errorBuilder: (_, __, ___) =>
                                      const Text('图片不可用')))),
                    ))),
            child: Image.file(file,
                cacheWidth: 480,
                height: 245,
                errorBuilder: (_, __, ___) => const Text('图片不可用')),
          )
        else
          const Text('无法解码'),
        Text('${p.path} · ${_size(p.bytes)}'),
      ]));
    }

    return Scaffold(
        appBar: AppBar(title: const Text('逐页对比')),
        body: SafeArea(
            child: ListView.builder(
          padding: const EdgeInsets.all(12),
          itemCount: lines.length + 1,
          itemBuilder: (ctx, i) {
            if (i == 0) {
              return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('左 · ${_label(a)}\n右 · ${_label(b)}'),
                    if (pair.identical)
                      for (final v in [a, b])
                        OutlinedButton(
                          onPressed: () => Navigator.pop(context, v),
                          child: Text(
                              '保留${v == a ? "左" : "右"}侧 · 最终清理可省 ${_size(v == a ? b.bytes : a.bytes)}'),
                        )
                    else
                      const Text('非逐页一致，仅供核对，不能移除。'),
                    const Text('点图放大检查文字和画质'),
                  ]);
            }
            final (x, y) = lines[i - 1];
            final label = x == null || y == null
                ? '增删页'
                : a.pages[x].same(b.pages[y])
                    ? '相同'
                    : a.pages[x].similar(b.pages[y])
                        ? '相似'
                        : '差异';
            return Column(children: [
              const Divider(),
              Text(label),
              Row(children: [side(a, x), side(b, y)])
            ]);
          },
        )));
  }
}
