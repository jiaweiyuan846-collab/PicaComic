import 'package:flutter/material.dart';
import '../library/search.dart';
import '../network/download.dart';

Future<bool> confirmCrossSource(
    BuildContext context, Iterable<(String, String)> remote) async {
  String key(String title) => Edition(('', ''), title, '', '', null).title;
  final titles = <String, Set<String>>{};
  for (final (source, title) in remote) {
    final normalized = key(title);
    if (normalized.isNotEmpty) {
      titles.putIfAbsent(normalized, () => {}).add(source.toLowerCase());
    }
  }
  final matches = <String>[];
  final manager = DownloadManager();
  for (int offset = 0; offset < manager.total; offset += 100) {
    for (final v in manager.libraryBooks(limit: 100, offset: offset)) {
      if (titles[key(v.title)]?.any((s) => s != v.source.toLowerCase()) ==
          true) {
        matches.add('${v.source} · ${v.language} · ${v.title}');
      }
    }
    if (offset + 100 < manager.total) await Future<void>.delayed(Duration.zero);
    if (!context.mounted) return false;
  }
  if (matches.isEmpty) return true;
  if (!context.mounted) return false;
  return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
                title: const Text('其他来源已有同名下载'),
                content: SingleChildScrollView(
                    child: Text(
                        '仅按标题提示，译本与内容可能不同。继续将下载所选版本。\n\n${matches.take(12).join("\n")}${matches.length > 12 ? "\n共 ${matches.length} 项" : ""}')),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('继续下载')),
                ],
              )) ??
      false;
}
