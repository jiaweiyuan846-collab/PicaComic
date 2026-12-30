import 'package:flutter/material.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';

class NetworkFavoritePage extends StatelessWidget {
  const NetworkFavoritePage(this.data, {super.key});

  final FavoriteData data;

  @override
  Widget build(BuildContext context) {
    final initial = SourceSession(data.key);
    return ValueListenableBuilder<int>(
      valueListenable: SessionGate.restored,
      builder: (context, epoch, _) {
        final session = SourceSession(data.key);
        final current = session.source?.favoriteData ??
            (initial.source == null && initial.epoch == epoch ? data : null);
        if (current == null) return const Center(child: Text(SourceSession.retry));
        return KeyedSubtree(
          key: ValueKey(epoch),
          child: current.multiFolder
              ? _MultiFolderFavoritesPage(current, session)
              : _NormalFavoritePage(current, session),
        );
      },
    );
  }
}

class _NormalFavoritePage extends ComicsPage<BaseComic> {
  const _NormalFavoritePage(this.data, this.session);

  final SourceSession session;
  final FavoriteData data;

  @override
  Future<Res<List<BaseComic>>> getComics(int i) {
    if (!session.isCurrent) return Future.value(const Res.error(SourceSession.retry));
    return data.loadComic(i);
  }

  @override
  String? get tag => "Network Comics Page: ${data.title}";

  @override
  String? get title => null;

  @override
  String get sourceKey => data.key;

  @override
  List<ComicTileMenuOption>? get addonMenuOptions {
    return [
      if (data.addOrDelFavorite != null)
        ComicTileMenuOption(
          "取消收藏".tl,
          Icons.playlist_remove_outlined,
          (id) async {
            if (id == null || !session.check()) return;
            final dialog = showLoadingDialog(App.globalContext!);
            try {
              final res = await data.addOrDelFavorite!(id, "0", false);
              if (!session.check()) return;
              if (res.error || !res.data) {
                showToast(message: res.errorMessage ?? "取消收藏失败".tl);
                return;
              }
            } catch (_) {
              showToast(message: "取消收藏失败".tl);
              return;
            } finally {
              dialog.close();
            }
            StateController.findOrNull<ComicsPageLogic<BaseComic>>(tag: tag)
                ?.refresh();
          },
        )
    ];
  }
}

class _MultiFolderFavoritesPage extends StatefulWidget {
  const _MultiFolderFavoritesPage(this.data, this.session);

  final SourceSession session;
  final FavoriteData data;

  @override
  State<_MultiFolderFavoritesPage> createState() =>
      _MultiFolderFavoritesPageState();
}

class _MultiFolderFavoritesPageState extends State<_MultiFolderFavoritesPage> {
  bool _loading = true;

  String? _errorMessage;

  Map<String, String>? folders;

  bool _requesting = false;

  void _reload() {
    if (mounted) setState(() => _loading = true);
  }

  void loadPage() async {
    if (_requesting) return;
    _requesting = true;
    try {
      final res = await Future.sync(() => widget.data.loadFolders!());
      if (!mounted) return;
      _errorMessage = res.errorMessage;
      if (res.success) folders = res.data;
    } catch (_) {
      _errorMessage = "加载失败".tl;
    } finally {
      _requesting = false;
      if (mounted) setState(() => _loading = false);
    }
  }

  void openFolder(String key, String title) {
    if (!widget.session.check()) return;
    context.to(() => _FavoriteFolder(widget.data, widget.session, key, title));
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      loadPage();
      return const Center(
        child: CircularProgressIndicator(),
      );
    } else if (_errorMessage != null) {
      return NetworkError(
          message: _errorMessage!, retry: _reload, withAppbar: false);
    } else {
      var length = folders!.length;
      if (widget.data.allFavoritesId != null) length++;
      final keys = folders!.keys.toList();

      return SmoothCustomScrollView(
        slivers: [
          SliverGridViewWithFixedItemHeight(
            delegate:
                SliverChildBuilderDelegate(childCount: length, (context, i) {
              if (widget.data.allFavoritesId != null) {
                if (i == 0) {
                  return _FolderTile(
                      session: widget.session,
                      name: "全部".tl,
                      onTap: () =>
                          openFolder(widget.data.allFavoritesId!, "全部".tl));
                } else {
                  i--;
                  return _FolderTile(
                    session: widget.session,
                    name: folders![keys[i]]!,
                    onTap: () => openFolder(keys[i], folders![keys[i]]!),
                    deleteFolder: widget.data.deleteFolder == null
                        ? null
                        : () => widget.data.deleteFolder!(keys[i]),
                    updateState: _reload,
                  );
                }
              } else {
                return _FolderTile(
                  session: widget.session,
                  name: folders![keys[i]]!,
                  onTap: () => openFolder(keys[i], folders![keys[i]]!),
                  deleteFolder: widget.data.deleteFolder == null
                      ? null
                      : () => widget.data.deleteFolder!(keys[i]),
                  updateState: _reload,
                );
              }
            }),
            maxCrossAxisExtent: 450,
            itemHeight: 64,
          ),
          if (widget.data.addFolder != null)
            SliverToBoxAdapter(
              child: SizedBox(
                height: 60,
                width: double.infinity,
                child: Center(
                  child: TextButton(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text("创建收藏夹".tl),
                        const Icon(
                          Icons.add,
                          size: 18,
                        ),
                      ],
                    ),
                    onPressed: () {
                      if (!widget.session.check()) return;
                      final page = widget;
                      showDialog(
                          context: context,
                          builder: (context) {
                            return _CreateFolderDialog(page.data, page.session, _reload);
                          });
                    },
                  ),
                ),
              ),
            )
        ],
      );
    }
  }
}

class _FolderTile extends StatelessWidget {
  const _FolderTile(
      {required this.session,
      required this.name,
      required this.onTap,
      this.deleteFolder,
      this.updateState});

  final SourceSession session;

  final String name;

  final Future<Res<bool>> Function()? deleteFolder;

  final void Function()? updateState;

  final void Function() onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      child: InkWell(
        onTap: onTap,
        borderRadius: const BorderRadius.all(Radius.circular(8)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 16, 8),
          child: Row(
            children: [
              const SizedBox(
                width: 16,
              ),
              Icon(
                Icons.folder,
                size: 35,
                color: Theme.of(context).colorScheme.secondary,
              ),
              const SizedBox(
                width: 16,
              ),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    name,
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.w500),
                  ),
                ),
              ),
              if (deleteFolder != null)
                IconButton(
                  icon: const Icon(Icons.delete_forever_outlined),
                  onPressed: () => onDeleteFolder(context),
                )
              else
                const Icon(Icons.arrow_right),
              if (deleteFolder == null)
                const SizedBox(
                  width: 8,
                )
            ],
          ),
        ),
      ),
    );
  }

  void onDeleteFolder(BuildContext context) {
    if (!session.check()) return;
    showDialog(
        context: context,
        builder: (context) {
          return AlertDialog(
            title: Text("确认删除".tl),
            content: Text("要删除这个收藏夹吗".tl),
            actions: [
              TextButton(
                  onPressed: () => App.globalBack(), child: Text("取消".tl)),
              TextButton(
                  onPressed: () async {
                    if (!session.check(dismiss: context)) return;
                    context.pop();
                    showToast(message: "正在删除收藏夹".tl);
                    try {
                      final res = await deleteFolder!();
                      if (!session.check()) return;
                      if (res.error || !res.data) {
                        showToast(message: res.errorMessage ?? "删除失败".tl);
                        return;
                      }
                    } catch (_) {
                      showToast(message: "删除失败".tl);
                      return;
                    }
                    showToast(message: "删除成功".tl);
                    updateState?.call();
                  },
                  child: Text("确认".tl)),
            ],
          );
        });
  }
}

class _CreateFolderDialog extends StatefulWidget {
  const _CreateFolderDialog(this.data, this.session, this.updateState);

  final SourceSession session;
  final FavoriteData data;

  final void Function() updateState;

  @override
  State<_CreateFolderDialog> createState() => _CreateFolderDialogState();
}

class _CreateFolderDialogState extends State<_CreateFolderDialog> {
  final controller = TextEditingController();
  final focusNode = FocusNode();
  bool loading = false;

  @override
  void dispose() {
    controller.dispose();
    focusNode.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (loading || !widget.session.check(dismiss: context)) return;
    setState(() => loading = true);
    Res<bool> result;
    try {
      result = await widget.data.addFolder!(controller.text);
    } catch (_) {
      result = Res.error("添加收藏失败".tl);
    }
    if (!mounted || ModalRoute.of(context)?.isActive == false) return;
    if (!widget.session.check(dismiss: context)) {
      setState(() => loading = false);
      return;
    }
    if (result.error || result.dataOrNull != true) {
      setState(() => loading = false);
      showToast(message: result.errorMessage ?? "添加收藏失败".tl);
      return;
    }
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) {
      route.navigator!.removeRoute(route);
    } else {
      context.pop();
    }
    showToast(message: "成功创建".tl);
    widget.updateState();
  }

  @override
  Widget build(BuildContext context) {
    focusNode.requestFocus();
    return SimpleDialog(
      title: Text("创建收藏夹".tl),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
          child: TextField(
            controller: controller,
            focusNode: focusNode,
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              labelText: "名称".tl,
            ),
          ),
        ),
        const SizedBox(
          width: 200,
          height: 10,
        ),
        if (loading)
          const SizedBox(
            child: Center(
              child: CircularProgressIndicator(),
            ),
          )
        else
          SizedBox(
              height: 35,
              child: Center(
                child: TextButton(
                    onPressed: _submit,
                    child: Text("提交".tl)),
              ))
      ],
    );
  }
}

class _FavoriteFolder extends ComicsPage<BaseComic> {
  const _FavoriteFolder(this.data, this.session, this.folderID, this.title);

  final SourceSession session;
  final FavoriteData data;

  final String folderID;

  @override
  final String title;

  @override
  Future<Res<List<BaseComic>>> getComics(int i) {
    if (!session.sameAccount) return Future.value(const Res.error(SourceSession.retry));
    return data.loadComic(i, folderID);
  }

  @override
  String? get tag => "Favorites Folder $folderID";

  @override
  String get sourceKey => data.key;

  @override
  List<ComicTileMenuOption>? get addonMenuOptions {
    final change = data.addOrDelFavorite;
    if (data.key != 'jm' || change == null) return null;
    return [
      ComicTileMenuOption("取消收藏".tl, Icons.playlist_remove_outlined,
          (id) async {
        if (id == null || !session.check()) return;
        final page = StateController.findOrNull<ComicsPageLogic<BaseComic>>(
            tag: tag);
        final dialog = showLoadingDialog(App.globalContext!);
        try {
          final result = await change(id, folderID, false);
          if (!session.check()) return;
          // JM returns the resulting favorite state. Removal must yield false.
          if (result.error || result.dataOrNull != false) {
            showToast(message: result.errorMessage ?? "取消收藏失败".tl);
            return;
          }
          page?.refresh();
        } catch (_) {
          showToast(message: "取消收藏失败".tl);
        } finally {
          dialog.close();
        }
      }),
    ];
  }
}
