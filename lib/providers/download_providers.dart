import 'dart:async';
import 'dart:io';

import 'dart:ui' show Color;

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
    this.coverSeed = const <int>[],
    this.status = DownloadQueueStatus.queued,
    this.error,
  });

  final String episodeId;

  /// 下载目录名：用当前季的 seriesId（多季剧各季目录独立，与播放页
  /// 按 `_seriesId` 探测本地文件的判据一致）。
  final String dramaId;
  final String dramaTitle;
  final int episodeNumber;

  /// 封面三色渐变 seed（离线展示用，与观看记录同一取舍）。
  final List<int> coverSeed;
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
        coverSeed: coverSeed,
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

  /// 从入队直到任务真正结束（含取消后的收尾）都算占用：防止取消后
  /// 旧任务还在收尾时重入队，两个任务写同一个 `.part`。
  final Set<String> _activeIds = <String>{};

  /// 用户已取消、但运行中的 `_run` 还没退出的集；`_run` 每个 await
  /// 回来都要查它，取址/写 meta 阶段的取消靠它生效。
  final Set<String> _cancelledIds = <String>{};
  int _running = 0;
  static const int _maxConcurrent = 2;

  ValueNotifier<double> progressOf(String episodeId) =>
      _progress.putIfAbsent(episodeId, () => ValueNotifier<double>(0));

  /// 占用中（排队 / 下载中 / 取消收尾中）都不可重入队。
  bool isQueuedOrRunning(String episodeId) => _activeIds.contains(episodeId);

  void enqueue(Drama drama, EpisodeInfo episode) {
    if (isQueuedOrRunning(episode.id)) {
      return;
    }
    // 同一集的旧条目（上次失败的残留）先清掉，避免列表出现重复行。
    queue.value = <DownloadQueueItem>[
      for (final DownloadQueueItem item in queue.value)
        if (item.episodeId != episode.id) item,
    ];
    _activeIds.add(episode.id);
    _progress[episode.id]?.value = 0;
    queue.value = <DownloadQueueItem>[
      ...queue.value,
      DownloadQueueItem(
        episodeId: episode.id,
        dramaId: episode.seriesId,
        dramaTitle: drama.title,
        episodeNumber: episode.number,
        coverSeed: <int>[
          for (final Color color in drama.coverColors) color.toARGB32(),
        ],
      ),
    ];
    _pendingOrder.add(episode.id);
    _pump();
  }

  void cancel(String episodeId) {
    _cancelledIds.add(episodeId);
    _tasks[episodeId]?.cancel();
    _pendingOrder.remove(episodeId);
    queue.value = <DownloadQueueItem>[
      for (final DownloadQueueItem item in queue.value)
        if (item.episodeId != episodeId) item,
    ];
    _progress.remove(episodeId);
    // `_activeIds` 不在这里移除：等 `_run` 退出时统一收，保证收尾期间
    // 不会重入队写出第二个 `.part`。
  }

  void _pump() {
    while (_running < _maxConcurrent && _pendingOrder.isNotEmpty) {
      final String episodeId = _pendingOrder.removeAt(0);
      if (_cancelledIds.remove(episodeId)) {
        _activeIds.remove(episodeId);
        continue;
      }
      final DownloadQueueItem? item = queue.value
          .where((DownloadQueueItem it) => it.episodeId == episodeId)
          .firstOrNull;
      if (item == null) {
        _activeIds.remove(episodeId);
        continue;
      }
      _update(item.copyWith(status: DownloadQueueStatus.running));
      unawaited(_run(item));
    }
  }

  Future<void> _run(DownloadQueueItem item) async {
    _running++;
    final String id = item.episodeId;
    try {
      final PlaybackRepository repo = _ref.read(playbackRepositoryProvider);
      final PlaybackBundle bundle = await repo.resolveForPlayback(id);
      if (_cancelledIds.remove(id)) {
        return;
      }
      final DownloadMedia? media = downloadMediaFor(bundle);
      if (media == null) {
        throw DownloadUnsupported(downloadUnsupportedReason(bundle));
      }
      final String root = await DownloadPaths.resolveRoot();
      if (_cancelledIds.remove(id)) {
        return;
      }
      await DownloadStore.writeMeta(
        root,
        item.dramaId,
        title: item.dramaTitle,
        coverSeed: item.coverSeed,
        episodeId: id,
        episodeNumber: item.episodeNumber,
      );
      if (_cancelledIds.remove(id)) {
        return;
      }
      final DownloadTask task = DownloadTask(
        media: media,
        userAgent: kCdnUserAgent,
        partFile: File(
          '${DownloadStore.episodePath(root, item.dramaId, id)}.part',
        ),
      );
      _tasks[id] = task;
      try {
        final ValueNotifier<double> progress = progressOf(id);
        await task.run(
          onProgress: (DownloadProgress p) => progress.value = p.fraction,
        );
      } finally {
        _tasks.remove(id);
      }
      // 完成：条目移出「下载中」列表（进度见下载页已下载 tab）。
      _removeFromQueue(id);
      _ref.invalidate(downloadStoreProvider);
    } on DownloadCancelled {
      return;
    } catch (error) {
      _update(
        item.copyWith(status: DownloadQueueStatus.failed, error: '$error'),
      );
    } finally {
      _activeIds.remove(id);
      _cancelledIds.remove(id);
      _running--;
      _pump();
    }
  }

  void _removeFromQueue(String episodeId) {
    queue.value = <DownloadQueueItem>[
      for (final DownloadQueueItem item in queue.value)
        if (item.episodeId != episodeId) item,
    ];
  }

  void _update(DownloadQueueItem next) {
    queue.value = <DownloadQueueItem>[
      for (final DownloadQueueItem item in queue.value)
        if (item.episodeId == next.episodeId) next else item,
    ];
  }
}

/// 常驻的下载管理器（应用级单例，随 ProviderScope 存活）。
final Provider<DownloadManager> downloadManagerProvider =
    Provider<DownloadManager>((Ref ref) => DownloadManager(ref));
