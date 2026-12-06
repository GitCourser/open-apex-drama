import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb, TargetPlatform, visibleForTesting;
import 'package:path_provider/path_provider.dart';

import '../app_state/download_prefs.dart';

/// 下载根目录解析：自定义目录优先，回退各平台默认位置。
///
/// 目录结构：
/// ```
/// <root>/ApexDrama/downloads/<dramaId>/meta.json
/// <root>/ApexDrama/downloads/<dramaId>/<episodeId>.mp4
/// ```
/// Android 用应用私有外部目录（免权限）；桌面端放「视频」目录，用户可见好删。
class DownloadPaths {
  DownloadPaths._();

  /// 测试注入：非空时绕过真实文件系统。
  @visibleForTesting
  static String? Function()? platformRootForTesting;

  /// resolveRoot 成功解析过的默认根目录缓存：让播放页的「是否已下载」
  /// 探测能走纯同步路径（widget 测试的 fake async 里不能做异步文件 IO）。
  static String? _cachedDefaultRoot;

  /// 同步可得的已知根目录（默认目录已缓存过 + 自定义目录）。未缓存过默认
  /// 目录时返回的列表不含默认目录——此时也不可能有已下载内容。
  static List<String> knownRootsSync() {
    final List<String> roots = <String>[];
    final String? def = _cachedDefaultRoot;
    if (def != null) {
      roots.add(def);
    }
    final String? custom = _customRootSync();
    if (custom != null && !roots.contains(custom)) {
      roots.add(custom);
    }
    return roots;
  }

  /// 自定义目录固定拼到 `<custom>/ApexDrama/downloads`：用户选的可能是
  /// 「视频」这类父目录，直接当根目录会把无关文件夹当成剧集展示甚至删除。
  static String? _customRootSync() {
    final String custom = customDownloadDirNotifier.value;
    if (custom.isEmpty) {
      return null;
    }
    return _join(<String>[custom, 'ApexDrama', 'downloads']);
  }

  /// 最终生效的下载根目录（已创建；失败回退时也保证存在）。
  static Future<String> resolveRoot() async {
    final String? custom = _customRootSync();
    if (custom != null) {
      final Directory dir = Directory(custom);
      try {
        await dir.create(recursive: true);
        return dir.path;
      } catch (_) {
        // 自定义目录不可写时回退默认位置。
      }
    }
    return _defaultRoot();
  }

  /// 下载页扫描用的全部已知根目录：默认 + 自定义（存在才返回）。
  static Future<List<String>> knownRoots() async {
    final List<String> roots = <String>[];
    try {
      final String def = await _defaultRoot();
      if (await Directory(def).exists()) {
        roots.add(def);
      }
    } catch (_) {}
    final String? custom = _customRootSync();
    if (custom != null && await Directory(custom).exists()) {
      if (!roots.contains(custom)) {
        roots.add(custom);
      }
    }
    return roots;
  }

  static Future<String> _defaultRoot() async {
    if (kIsWeb) {
      throw UnsupportedError('Web 不支持本地下载');
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      // 应用私有外部目录：免存储权限，卸载自动清理。
      final Directory? ext = await getExternalStorageDirectory();
      final Directory base =
          ext ?? await getApplicationDocumentsDirectory();
      final String root = _join(<String>[base.path, 'ApexDrama', 'downloads']);
      _cachedDefaultRoot = root;
      return root;
    }
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final Directory docs = await getApplicationDocumentsDirectory();
      final String root = _join(<String>[docs.path, 'ApexDrama', 'downloads']);
      _cachedDefaultRoot = root;
      return root;
    }
    // 桌面端：视频目录（Windows: %USERPROFILE%\Videos；macOS: ~/Movies）。
    final String? videos = _videosRoot();
    final String root = videos != null
        ? _join(<String>[videos, 'ApexDrama', 'downloads'])
        : _join(<String>[
            (await getApplicationDocumentsDirectory()).path,
            'ApexDrama',
            'downloads',
          ]);
    _cachedDefaultRoot = root;
    return root;
  }

  static String? _videosRoot() {
    final String? Function()? injected = platformRootForTesting;
    if (injected != null) {
      return injected();
    }
    if (Platform.isMacOS) {
      final String? home = Platform.environment['HOME'];
      return home == null ? null : _join(<String>[home, 'Movies']);
    }
    if (Platform.isWindows) {
      // 视频库通常在 %USERPROFILE%\Videos；取不到时回退文档目录。
      final String? profile = Platform.environment['USERPROFILE'];
      return profile == null ? null : _join(<String>[profile, 'Videos']);
    }
    return null;
  }

  static String _join(List<String> parts) =>
      parts.join(Platform.pathSeparator);
}
