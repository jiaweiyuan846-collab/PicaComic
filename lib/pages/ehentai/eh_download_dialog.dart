import 'package:flutter/material.dart';
import 'package:pica_comic/base.dart' show downloadManager;
import 'package:pica_comic/comic_source/comic_source.dart'
    show SessionGate, SourceSession;
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/archive_approval.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/eh_network/get_gallery_id.dart';
import 'package:pica_comic/tools/translations.dart';

const archiveConfirmationNeeded = '需要重新确认';
const archiveCheckUnavailable = '网络不通，稍后再试';
const _paymentWarning = '这个归档之前可能已经付过费，再次确认可能会重复扣费';

/// Both entry points fetch the current prices. Dismissing this dialog does
/// not change a queue entry, cancel a download or remove any local data.
Future<void> showEhDownloadDialog(BuildContext parent, Gallery gallery,
    {EhDownloadingItem? pending}) async {
  final id = getGalleryId(gallery.link);
  final session = SourceSession('ehentai');
  final waiting = pending ?? downloadManager.waitingEhArchive(id);
  final submitted = waiting?.previouslySubmitted == true;
  int? current = submitted ? null : waiting?.downloadType ?? 0;
  var currentGallery = submitted ? waiting!.gallery : gallery;
  var archive = currentGallery.auth?['archiveDownload'];
  var sameMember = EhArchiveApproval.watchMember(archive);
  bool loading = true;
  bool requesting = false;
  ArchiveDownloadInfo? info;
  bool cancelUnlock = false;
  bool unavailable = false;

  // A submitted archive may have become available since the last check.
  // Never offer another payment until a fresh GET returns a real quote.
  if (submitted) {
    ArchiveCheck? result;
    try {
      result = await downloadManager.recheckEhArchive(waiting!);
    } catch (_) {
      if (parent.mounted) showToast(message: archiveCheckUnavailable);
      return;
    }
    if (!parent.mounted || !session.check() || result == null) return;
    if (result is ArchiveReady) {
      downloadManager.start(retryDeferred: false);
      return;
    }
    if (result is! ArchiveDownloadInfo || !waiting.previouslySubmitted) {
      if (pending == null) showToast(message: archiveCheckUnavailable);
      return;
    }
    info = result;
    loading = false;
  }

  bool checkPrice(BuildContext context) {
    if (!session.check(dismiss: context)) return false;
    if (sameMember()) return true;
    showToast(message: archiveConfirmationNeeded);
    context.pop();
    return false;
  }

  void startDownload(int type, {String? link}) {
    if (downloadManager.isExists(id)) {
      showToast(message: "已下载".tl);
      return;
    }
    if (waiting != null) {
      if (!downloadManager.confirmEhArchive(waiting, currentGallery, type,
          link: link)) {
        showToast(message: archiveConfirmationNeeded);
        return;
      }
    } else {
      if (downloadManager.isQueued(id)) {
        showToast(message: "下载中".tl);
        return;
      }
      downloadManager.addEhDownload(gallery, type, link);
      if (downloadManager.waitingEhArchive(id) != null) {
        showToast(message: archiveConfirmationNeeded);
        return;
      }
    }
    showToast(message: "已加入下载队列".tl);
  }

  showDialog(
      context: parent,
      builder: (dialogContext) => ListenableBuilder(
          listenable: Listenable.merge(
              [SessionGate.restored, EhArchiveApproval.revoked]),
          builder: (context, _) => Dialog(
                child: StatefulBuilder(
                  builder: (context, setState) {
                    void load() async {
                      if (requesting ||
                          !session.sameAccount ||
                          (archive == null && waiting == null)) {
                        return;
                      }
                      requesting = true;
                      try {
                        if (waiting != null && !cancelUnlock) {
                          // The saved gallery may have no archive address, or
                          // the link may have been issued for the old login.
                          final live =
                              await EhNetwork().getGalleryInfo(gallery.link);
                          if (!context.mounted ||
                              !session.check(dismiss: context)) {
                            return;
                          }
                          if (live.error ||
                              getGalleryId(live.data.link) != id) {
                            return;
                          }
                          currentGallery = live.data;
                          archive = currentGallery.auth?['archiveDownload'];
                          sameMember = EhArchiveApproval.watchMember(archive);
                        }
                        final endpoint = archive;
                        if (endpoint == null) return;
                        final res = cancelUnlock
                            ? await EhNetwork()
                                .cancelAndReloadArchiveInfo(info!)
                            : await EhNetwork()
                                .getArchiveDownloadInfo(endpoint);
                        if (!context.mounted ||
                            !session.check(dismiss: context)) {
                          return;
                        }
                        switch (res.dataOrNull) {
                          case ArchiveReady(:final link):
                            if (checkPrice(context)) {
                              startDownload(waiting?.downloadType ?? 1,
                                  link: link);
                              context.pop();
                            }
                          case ArchiveDownloadInfo prices:
                            info = prices;
                          case ArchiveUnavailable() || null:
                            unavailable = true;
                            info = null;
                        }
                      } catch (_) {
                        if (context.mounted) showToast(message: "网络错误".tl);
                      } finally {
                        cancelUnlock = requesting = loading = false;
                        if (context.mounted) setState(() {});
                      }
                    }

                    if (loading) load();

                    return Container(
                      width: 350,
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text("下载".tl, style: const TextStyle(fontSize: 20))
                              .paddingLeft(16),
                          const Divider(),
                          RadioListTile(
                              value: 0,
                              groupValue: current,
                              onChanged: (value) =>
                                  setState(() => current = value as int),
                              title: Text("普通下载".tl)),
                          ExpansionTile(
                            initiallyExpanded: waiting != null,
                            title: Text("归档下载".tl),
                            shape: Border.all(color: Colors.transparent),
                            children: [
                              if (!session.sameAccount ||
                                  (archive == null && waiting == null) ||
                                  (!loading && info == null))
                                Text(!session.sameAccount
                                    ? SourceSession.retry
                                    : unavailable
                                        ? archiveCheckUnavailable
                                        : "加载失败".tl)
                              else if (loading)
                                const CircularProgressIndicator()
                                    .paddingVertical(8)
                                    .toCenter()
                              else
                                Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (submitted)
                                      const Padding(
                                        padding: EdgeInsets.symmetric(
                                            horizontal: 16),
                                        child: Text(_paymentWarning),
                                      ),
                                    RadioListTile(
                                      value: 1,
                                      groupValue: current,
                                      onChanged: (value) => setState(
                                          () => current = value as int),
                                      title: Text("Original".tl),
                                      subtitle: Text(
                                          "${info!.originCost} ${info!.originSize}"),
                                    ),
                                    RadioListTile(
                                      value: 2,
                                      groupValue: current,
                                      onChanged: (value) => setState(
                                          () => current = value as int),
                                      title: Text("Resample".tl),
                                      subtitle: Text(
                                          "${info!.resampleCost} ${info!.resampleSize}"),
                                    ),
                                    if (info!.cancelUnlockUrl != null)
                                      ListTile(
                                        leading: const Icon(Icons.lock_open),
                                        title: Text("取消解锁".tl),
                                        subtitle: Text("长按执行此操作".tl),
                                        onLongPress: () {
                                          if (!checkPrice(context)) return;
                                          setState(() {
                                            cancelUnlock = true;
                                            loading = true;
                                          });
                                        },
                                      ).paddingLeft(6),
                                  ],
                                )
                            ],
                          ),
                          FilledButton(
                            onPressed: (submitted && !session.sameAccount) ||
                                    current == null ||
                                    (current != 0 && (loading || info == null))
                                ? null
                                : () {
                                    final valid = current == 0
                                        ? session.check(dismiss: context)
                                        : checkPrice(context);
                                    if (!valid) return;
                                    startDownload(current!);
                                    context.pop();
                                  },
                            child: Text("确认".tl),
                          ).toCenter()
                        ],
                      ),
                    );
                  },
                ),
              )));
}
