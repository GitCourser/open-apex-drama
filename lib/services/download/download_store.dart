import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// 下载本地索引：扫描各已知根目录，读 `meta.json` + 枚举成品文件。
///
/// 目录约定见 `download/download_paths.dart`。`.part` 半成品不进索引；
/// 超过 24 小时的半成品视为中断残留，扫描时清理。
class DownloadStore {
  DownloadStore(this._roots);

  final List<String> _roots;

  /// 扫描全部已知根目录，按 dramaId 汇总；同一 dramaId 出现在多个根目录时
  /// 合并分集（自定义目录与默认目录切换前后各下载一部分的场景）。
  Future<DownloadSnapshot> scan() async {
    final Map<String, DownloadedDrama> dramas = <String, DownloadedDrama>{};
    for (final String root in _roots) {
      final Directory rootDir = Directory(root);
      if (!await rootDir.exists()) {
        continue;
      }
      await for (final FileSystemEntity entry in rootDir.list()) {
        if (entry is! Directory) {
          continue;
        }
        final DownloadedDrama? drama = await _scanDrama(root, entry.path);
        if (drama == null) {
          continue;
        }
        final DownloadedDrama? existing = dramas[drama.id];
        if (existing == null) {
          dramas[drama.id] = drama;
        } else {
          dramas[drama.id] = existing.mergeEpisodes(drama);
        }
      }
    }
    final List<DownloadedDrama> list = dramas.values.toList()
      ..sort((a, b) => a.title.compareTo(b.title));
    return DownloadSnapshot(dramas: list);
  }

  Future<DownloadedDrama?> _scanDrama(String root, String dirPath) async {
    final String id = dirPath.split(Platform.pathSeparator).last;
    final File metaFile = File(
      '$dirPath${Platform.pathSeparator}meta.json',
    );
    // 只认我们自己写的剧目录（必须带 meta.json）：防止把用户目录里
    // 恰好有 mp4 的无关文件夹当成剧集展示甚至删除。
    if (!await metaFile.exists()) {
      return null;
    }
    String title = id;
    List<int> seed = const <int>[];
    Map<String, int> numbers = const <String, int>{};
    if (await metaFile.exists()) {
      try {
        final Map<String, dynamic> meta =
            jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
        title = meta['title'] is String ? meta['title'] as String : title;
        if (meta['coverSeed'] is List) {
          seed = <int>[
            for (final Object? v in meta['coverSeed'] as List)
              if (v is int) v,
          ];
        }
        if (meta['episodes'] is List) {
          numbers = <String, int>{
            for (final Object? item in meta['episodes'] as List)
              if (item is Map && item['id'] is String && item['number'] is int)
                item['id'] as String: item['number'] as int,
          };
        }
      } catch (_) {
        // meta 损坏时按目录名展示，不影响已下载文件的可用性。
      }
    }
    final Map<String, DownloadedEpisode> episodes = <String, DownloadedEpisode>{};
    await for (final FileSystemEntity entry in Directory(dirPath).list()) {
      if (entry is! File) {
        continue;
      }
      final String name = entry.path.split(Platform.pathSeparator).last;
      if (name == 'meta.json') {
        continue;
      }
      if (name.endsWith('.part')) {
        unawaitedCleanup(entry);
        continue;
      }
      if (!name.endsWith('.mp4')) {
        continue;
      }
      final int stat = (await entry.stat()).size;
      episodes[name.substring(0, name.length - 4)] = DownloadedEpisode(
        episodeId: name.substring(0, name.length - 4),
        sizeBytes: stat,
        number: numbers[name.substring(0, name.length - 4)] ?? 0,
      );
    }
    if (episodes.isEmpty) {
      return null;
    }
    return DownloadedDrama(
      id: id,
      title: title,
      coverSeed: seed,
      episodes: Map<String, DownloadedEpisode>.of(episodes),
    );
  }

  /// 残留半成品延迟清理：进行中的任务可能还握着句柄，删不掉就算了。
  static void unawaitedCleanup(File part) {
    Future<void>(() async {
      try {
        final DateTime modified = (await part.stat()).modified;
        if (DateTime.now().difference(modified) > const Duration(hours: 24)) {
          await part.delete();
        }
      } catch (_) {}
    });
  }

  /// 成品文件路径（固定 .mp4 扩展名）。
  static String episodePath(String root, String dramaId, String episodeId) =>
      '$root${Platform.pathSeparator}$dramaId'
      '${Platform.pathSeparator}$episodeId.mp4';

  /// 写 `meta.json`（剧名 + 封面色 seed + 分集号），下载新集时累积分集记录。
  /// 同剧并发下载时经 [_metaLocks] 串行化读改写。
  static Future<void> writeMeta(
    String root,
    String dramaId, {
    required String title,
    required List<int> coverSeed,
    required String episodeId,
    required int episodeNumber,
  }) {
    final File meta = File(
      '$root${Platform.pathSeparator}$dramaId'
      '${Platform.pathSeparator}meta.json',
    );
    final Future<void> pending =
        _metaLocks[meta.path] ?? Future<void>.value();
    final Future<void> next = pending.then(
      (_) => _writeMetaLocked(meta, title, coverSeed, episodeId, episodeNumber),
    );
    _metaLocks[meta.path] = next.whenComplete(() {
      // 任务链结束后清锁，避免长期驻留。
      if (identical(_metaLocks[meta.path], next)) {
        _metaLocks.remove(meta.path);
      }
    });
    return next;
  }

  static Future<void> _writeMetaLocked(
    File meta,
    String title,
    List<int> coverSeed,
    String episodeId,
    int episodeNumber,
  ) async {
    await meta.parent.create(recursive: true);
    Map<String, dynamic> data = <String, dynamic>{};
    if (await meta.exists()) {
      try {
        final Object? decoded = jsonDecode(await meta.readAsString());
        if (decoded is Map<String, dynamic>) {
          data = decoded;
        }
      } catch (_) {}
    }
    data['title'] = title;
    data['coverSeed'] = coverSeed;
    final List<dynamic> episodes =
        data['episodes'] is List ? data['episodes'] as List<dynamic> : <dynamic>[];
    final bool recorded = episodes.any(
      (Object? item) => item is Map && item['id'] == episodeId,
    );
    if (!recorded) {
      episodes.add(<String, dynamic>{
        'id': episodeId,
        'number': episodeNumber,
      });
    }
    data['episodes'] = episodes;
    await meta.writeAsString(jsonEncode(data));
  }

  /// 删除一集的成品文件；删除后剧目录没有其他集（含下载中的 `.part`）
  /// 时连目录一起清掉。目录里还有 `.part` 说明同剧有集正在下载，保留目录
  /// 避免打断进行中的写盘。
  static Future<void> deleteEpisode(
    String root,
    String dramaId,
    String episodeId,
  ) async {
    final Directory dramaDir =
        Directory('$root${Platform.pathSeparator}$dramaId');
    final File file = File(episodePath(root, dramaId, episodeId));
    if (await file.exists()) {
      await file.delete();
    }
    bool hasOthers = false;
    if (await dramaDir.exists()) {
      await for (final FileSystemEntity entry in dramaDir.list()) {
        if (entry is File &&
            (entry.path.endsWith('.mp4') || entry.path.endsWith('.part'))) {
          hasOthers = true;
          break;
        }
      }
      if (!hasOthers) {
        await dramaDir.delete(recursive: true);
      }
    }
  }

  /// 同一剧目录的 meta.json 写锁：并发下载同剧多集时串行化读改写，
  /// 避免后写覆盖前写丢分集记录。
  static final Map<String, Future<void>> _metaLocks =
      <String, Future<void>>{};
}

@immutable
class DownloadedEpisode {
  const DownloadedEpisode({
    required this.episodeId,
    required this.sizeBytes,
    this.number = 0,
  });

  final String episodeId;
  final int sizeBytes;

  /// 集号（meta.json 记录）；0 表示旧数据没记，展示时退化为「未知集」。
  final int number;
}

@immutable
class DownloadedDrama {
  const DownloadedDrama({
    required this.id,
    required this.title,
    required this.coverSeed,
    required this.episodes,
  });

  final String id;
  final String title;

  /// 封面三色渐变 seed（真实封面 URL 带签名会过期，与观看记录同一取舍）。
  final List<int> coverSeed;
  final Map<String, DownloadedEpisode> episodes;

  bool hasEpisode(String episodeId) => episodes.containsKey(episodeId);

  /// 合并另一根目录扫到的同 id 剧：分集取并集（同 id 以先扫描到的为准），
  /// 剧名 / 封面沿用现有值（同一部剧，两个根目录的 meta 内容一致）。
  DownloadedDrama mergeEpisodes(DownloadedDrama other) {
    final Map<String, DownloadedEpisode> merged =
        Map<String, DownloadedEpisode>.of(episodes);
    for (final MapEntry<String, DownloadedEpisode> entry in other.episodes.entries) {
      merged.putIfAbsent(entry.key, () => entry.value);
    }
    return DownloadedDrama(
      id: id,
      title: title,
      coverSeed: coverSeed,
      episodes: merged,
    );
  }
}

@immutable
class DownloadSnapshot {
  const DownloadSnapshot({required this.dramas});

  final List<DownloadedDrama> dramas;

  bool hasEpisode(String dramaId, String episodeId) => dramas.any(
        (DownloadedDrama d) => d.id == dramaId && d.hasEpisode(episodeId),
      );
}
