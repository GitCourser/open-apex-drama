import 'dart:convert';
import 'dart:io';

import 'package:apexduanju/services/download/download_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('apexdl_store');
  });

  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  test('扫描出剧与集，meta.json 提供剧名', () async {
    final String dramaDir =
        '${root.path}${Platform.pathSeparator}d1';
    await Directory(dramaDir).create(recursive: true);
    await File(
      '$dramaDir${Platform.pathSeparator}meta.json',
    ).writeAsString(jsonEncode(<String, dynamic>{
      'title': '闪婚老公是财阀',
      'coverSeed': <int>[1, 2, 3],
    }));
    await File('$dramaDir${Platform.pathSeparator}e1.mp4')
        .writeAsBytes(<int>[1, 2, 3]);
    await File('$dramaDir${Platform.pathSeparator}e2.mp4')
        .writeAsBytes(<int>[1, 2, 3, 4]);

    final DownloadSnapshot snapshot = await DownloadStore(<String>[root.path]).scan();
    expect(snapshot.dramas, hasLength(1));
    final DownloadedDrama drama = snapshot.dramas.first;
    expect(drama.title, '闪婚老公是财阀');
    expect(drama.coverSeed, <int>[1, 2, 3]);
    expect(drama.hasEpisode('e1'), isTrue);
    expect(drama.hasEpisode('e2'), isTrue);
    expect(drama.episodes['e2']!.sizeBytes, 4);
    expect(snapshot.hasEpisode('d1', 'e1'), isTrue);
    expect(snapshot.hasEpisode('d1', 'missing'), isFalse);
  });

  test('.part 半成品与空目录不进索引', () async {
    final String dramaDir =
        '${root.path}${Platform.pathSeparator}d2';
    await Directory(dramaDir).create(recursive: true);
    // 把 mtime 拨到 25 小时前，模拟中断残留。
    await File('$dramaDir${Platform.pathSeparator}e9.mp4.part')
        .writeAsBytes(<int>[1]);
    await File('$dramaDir${Platform.pathSeparator}e9.mp4.part')
        .setLastModified(DateTime.now().subtract(const Duration(hours: 25)));

    final DownloadSnapshot snapshot =
        await DownloadStore(<String>[root.path]).scan();
    expect(snapshot.dramas, isEmpty);
  });

  test('meta.json 损坏时按目录名兜底', () async {
    final String dramaDir =
        '${root.path}${Platform.pathSeparator}d3';
    await Directory(dramaDir).create(recursive: true);
    await File('$dramaDir${Platform.pathSeparator}meta.json')
        .writeAsString('not json');
    await File('$dramaDir${Platform.pathSeparator}e1.mp4')
        .writeAsBytes(<int>[1]);

    final DownloadSnapshot snapshot =
        await DownloadStore(<String>[root.path]).scan();
    expect(snapshot.dramas.first.title, 'd3');
  });

  test('同一 dramaId 在多个根目录时分集合并', () async {
    final Directory root2 =
        await Directory.systemTemp.createTemp('apexdl_store2');
    addTearDown(() async {
      try {
        await root2.delete(recursive: true);
      } catch (_) {}
    });
    for (final Directory dir in <Directory>[root, root2]) {
      final String dramaDir =
          '${dir.path}${Platform.pathSeparator}d1';
      await Directory(dramaDir).create(recursive: true);
      await File(
        '$dramaDir${Platform.pathSeparator}meta.json',
      ).writeAsString(jsonEncode(<String, dynamic>{
        'title': '闪婚老公是财阀',
        'coverSeed': <int>[7],
      }));
    }
    await File(
      '${root.path}${Platform.pathSeparator}d1'
      '${Platform.pathSeparator}e1.mp4',
    ).writeAsBytes(<int>[1]);
    await File(
      '${root2.path}${Platform.pathSeparator}d1'
      '${Platform.pathSeparator}e6.mp4',
    ).writeAsBytes(<int>[1, 2]);

    final DownloadSnapshot snapshot = await DownloadStore(
      <String>[root.path, root2.path],
    ).scan();
    expect(snapshot.dramas, hasLength(1));
    expect(snapshot.dramas.first.hasEpisode('e1'), isTrue);
    expect(snapshot.dramas.first.hasEpisode('e6'), isTrue);
  });

  test('没有 meta.json 的目录不进索引（自定义目录防误收）', () async {
    final String strayDir =
        '${root.path}${Platform.pathSeparator}用户的旅行视频';
    await Directory(strayDir).create(recursive: true);
    await File('$strayDir${Platform.pathSeparator}trip.mp4')
        .writeAsBytes(<int>[1]);

    final DownloadSnapshot snapshot =
        await DownloadStore(<String>[root.path]).scan();
    expect(snapshot.dramas, isEmpty);
  });
}
