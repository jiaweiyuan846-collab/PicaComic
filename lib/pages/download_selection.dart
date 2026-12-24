import 'package:flutter/material.dart';

import '../components/components.dart' show isBlocked;
import '../foundation/local_favorites.dart';
import '../network/base_comic.dart';
import '../network/download.dart';
import '../tools/translations.dart';
import 'favorites/local_favorites.dart';

/// Comics chosen in a result list to be downloaded without opening them.
class DownloadSelection extends ChangeNotifier {
  final _comics = <String, BaseComic>{};

  /// Comics which were displayed, for lists loading each comic on its own.
  final seen = <String, BaseComic>{};

  bool _active = false;

  bool get active => _active;

  int get length => _comics.length;

  bool contains(BaseComic comic) => _comics.containsKey(comic.id);

  void start() {
    _active = true;
    notifyListeners();
  }

  void stop() {
    _active = false;
    _comics.clear();
    notifyListeners();
  }

  /// For a new list, the listeners are being rebuilt anyway.
  void reset() {
    _active = false;
    _comics.clear();
    seen.clear();
  }

  void toggle(BaseComic comic) {
    if (_comics.remove(comic.id) == null) _comics[comic.id] = comic;
    notifyListeners();
  }

  /// Selects everything which can still be downloaded, or nothing if that is
  /// already selected.
  void toggleAll(Iterable<BaseComic> comics) {
    final open = comics
        .where((c) => isBlocked(c) == null && stateOf(c) == null)
        .toList();
    if (open.every(contains)) {
      for (final comic in open) {
        _comics.remove(comic.id);
      }
    } else {
      for (final comic in open) {
        _comics[comic.id] = comic;
      }
    }
    notifyListeners();
  }

  /// Why a comic needs no download, or null.
  static String? stateOf(BaseComic comic) {
    try {
      final id = FavoriteItem.fromBaseComic(comic).toDownloadId();
      if (DownloadManager().isExists(id)) return "已下载";
      if (DownloadManager().isQueued(id)) return "下载中";
    } catch (_) {
      // Unknown ids are reported when the download is added.
    }
    return null;
  }

  Future<void> download() async {
    if (_comics.isEmpty) return;
    final items = _comics.values.map(FavoriteItem.fromBaseComic).toList();
    if (await downloadFavorites(items)) stop();
  }
}

class SelectableComic extends StatelessWidget {
  const SelectableComic(
      {super.key,
      required this.selection,
      required this.comic,
      required this.child});

  final DownloadSelection selection;

  final BaseComic comic;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (isBlocked(comic) != null) return child;
    selection.seen[comic.id] = comic;
    return ListenableBuilder(
      listenable: selection,
      child: child,
      builder: (context, child) {
        final colors = Theme.of(context).colorScheme;
        final chosen = selection.contains(comic);
        final state =
            selection.active ? DownloadSelection.stateOf(comic) : null;
        return Stack(
          children: [
            Positioned.fill(
              child: IgnorePointer(ignoring: selection.active, child: child),
            ),
            if (selection.active)
              Positioned.fill(
                child: Material(
                  color: chosen
                      ? colors.primary.withOpacity(0.16)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap:
                        state == null ? () => selection.toggle(comic) : null,
                    child: Align(
                      alignment: Alignment.topRight,
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: state != null
                            ? Chip(
                                label: Text(state.tl),
                                visualDensity: VisualDensity.compact,
                              )
                            : Icon(
                                chosen
                                    ? Icons.check_circle
                                    : Icons.radio_button_unchecked,
                                color: colors.primary,
                              ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Starts choosing comics, placed inside a search bar.
class SelectionButton extends StatelessWidget {
  const SelectionButton(this.selection, {super.key});

  final DownloadSelection selection;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: selection,
        builder: (context, _) => IconButton(
          tooltip: "多选下载".tl,
          isSelected: selection.active,
          icon: const Icon(Icons.checklist),
          onPressed: selection.active ? selection.stop : selection.start,
        ),
      );
}

class SelectionBar extends StatelessWidget {
  const SelectionBar(this.selection, {super.key, required this.comics});

  final DownloadSelection selection;

  /// The comics loaded so far.
  final Iterable<BaseComic> Function() comics;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: selection,
        builder: (context, _) {
          if (!selection.active) return const SizedBox();
          return Material(
            elevation: 3,
            color: Theme.of(context).colorScheme.surfaceContainer,
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 6, 16, 6),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: "取消".tl,
                      icon: const Icon(Icons.close),
                      onPressed: selection.stop,
                    ),
                    Expanded(
                      child: Text("已选择 @num 个项目"
                          .tlParams({"num": selection.length.toString()})),
                    ),
                    TextButton(
                      onPressed: () => selection.toggleAll(comics()),
                      child: Text("全选".tl),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      icon: const Icon(Icons.download),
                      onPressed:
                          selection.length == 0 ? null : selection.download,
                      label: Text("下载".tl),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
}
