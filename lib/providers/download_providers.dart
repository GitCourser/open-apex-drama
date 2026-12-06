import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../download/download_paths.dart';
import '../models/drama.dart';
import '../data/repository/repositories.dart';
import '../models/playback.dart';
import '../player/video_output.dart' show kCdnUserAgent;
import '../services/download/download_media.dart';
import '../services/download/download_store.dart';
import '../services/download/download_task.dart';
import 'data_providers.dart';

/// 已下载索引（磁盘扫描）；下载完成后 invalidate 刷新。
final FutureProvider<DownloadSnapshot> downloadStoreProvider =
    FutureProvider<DownloadSnapshot>((Ref ref) async {
  final List<String> roots = await DownloadPaths.knownRoots();
  return DownloadStore(roots).scan();
});

/// 下载队列的单条任务（UI 状态）。
@immutable
class DownloadQueueItem {
  const DownloadQueueItem({
    required this.episodeId,
    required this.dramaId,
    required this.dramaTitle,
    required this.episodeNumber,
    this.status = DownloadQueueStatus.queued,
    this.error,
  });

  final String episodeId;
  final String dramaId;
  final String dramaTitle;
  final int episodeNumber;
  final DownloadQueueStatus status;
  final String? error;

  DownloadQueueItem copyWith({
    DownloadQueueStatus? status,
    String? error,
  }) =>
      DownloadQueueItem(
        episodeId: episodeId,
        dramaId: dramaId,
        dramaTitle: dramaTitle,
        episodeNumber: episodeNumber,
        status: status ?? this.status,
        error: error,
      );
}

enum DownloadQueueStatus { queued, running, completed, failed }

/// 下载管理器：并发上限 2 的 FIFO 队列，进度经 [progressOf] 暴露。
///
/// 不做断点续传：App 被杀后任务丢失，重下即可（.part 残留由
/// DownloadStore 扫描时清理）。
class DownloadManager {
  DownloadManager(this._ref);

  final Ref _ref;
  final ValueNotifier<List<DownloadQueueItem>> queue =
      ValueNotifier<List<DownloadQueueItem>>(const <DownloadQueueItem>[]);
  final Map<String, ValueNotifier<double>> _progress =
      <String, ValueNotifier<double>>{};
  final Map<String, DownloadTask> _tasks = <String, DownloadTask>{};
  final List<String> _pendingOrder = <String>[];
  int _running = 0;
  static const int _maxConcurrent = 2;

  ValueNotifier<double> progressOf(String episodeId) =>
      _progress.putIfAbsent(episodeId, () => ValueNotifier<double>(0));

  bool isQueuedOrRunning(String episodeId) => queue.value.any(
        (DownloadQueueItem item) =>
            item.episodeId == episodeId &&
            (item.status == DownloadQueueStatus.queued ||
                item.status == DownloadQueueStatus.running),
      );

  void enqueue(Drama drama, EpisodeInfo episode) {
    if (isQueuedOrRunning(episode.id)) {
      return;
    }
    _progress[episode.id]?.value = 0;
    queue.value = <DownloadQueueItem>[
      ...queue.value,
      DownloadQueueItem(
        episodeId: episode.id,
        dramaId: drama.id,
        dramaTitle: drama.title,
        episodeNumber: episode.number,
      ),
    ];
    _pendingOrder.add(episode.id);
    _pump();
  }

  void cancel(String episodeId) {
    _tasks[episodeId]?.cancel();
    _pendingOrder.remove(episodeId);
    queue.value = <DownloadQueueItem>[
      for (final DownloadQueueItem item in queue.value)
        if (item.episodeId != episodeId) item,
    ];
    _progress.remove(episodeId);
  }

  void _pump() {
    while (_running < _maxConcurrent && _pendingOrder.isNotEmpty) {
      final String episodeId = _pendingOrder.removeAt(0);
      final DownloadQueueItem? item = queue.value
          .where((DownloadQueueItem it) => it.episodeId == episodeId)
          .firstOrNull;
      if (item == null) {
        continue;
      }
      _update(item.copyWith(status: DownloadQueueStatus.running));
      unawaited(_run(item));
    }
  }

  Future<void> _run(DownloadQueueItem item) async {
    _running++;
    try {
      final PlaybackRepository repo = _ref.read(playbackRepositoryProvider);
      final PlaybackBundle bundle =
          await repo.resolveForPlayback(item.episodeId);
      final DownloadMedia? media = downloadMediaFor(bundle);
      if (media == null) {
        throw DownloadUnsupported(downloadUnsupportedReason(bundle));
      }
      final String root = await DownloadPaths.resolveRoot();
      await DownloadStore.writeMeta(
        root,
        item.dramaId,
        title: item.dramaTitle,
        coverSeed: const <int>[],
        episodeId: item.episodeId,
        episodeNumber: item.episodeNumber,
      );
      final DownloadTask task = DownloadTask(
        media: media,
        userAgent: kCdnUserAgent,
        partFile: File(
          '${DownloadStore.episodePath(root, item.dramaId, item.episodeId)}.part',
        ),
      );
      _tasks[item.episodeId] = task;
      try {
        final ValueNotifier<double> progress = progressOf(item.episodeId);
        await task.run(
          onProgress: (DownloadProgress p) => progress.value = p.fraction,
        );
      } finally {
        _tasks.remove(item.episodeId);
      }
      _update(item.copyWith(status: DownloadQueueStatus.completed));
      _ref.invalidate(downloadStoreProvider);
    } on DownloadCancelled {
      return;
    } catch (error) {
      _update(
        item.copyWith(status: DownloadQueueStatus.failed, error: '$error'),
      );
    } finally {
      _running--;
      _pump();
    }
  }

  void _update(DownloadQueueItem next) {
    queue.value = <DownloadQueueItem>[
      for (final DownloadQueueItem item in queue.value)
        if (item.episodeId == next.episodeId) next else item,
    ];
  }
}

/// 常驻的下载管理器（挂 AppShell 的生命周期）。
final Provider<DownloadManager> downloadManagerProvider =
    Provider<DownloadManager>((Ref ref) => DownloadManager(ref));
