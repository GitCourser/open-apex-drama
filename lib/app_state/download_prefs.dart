import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 下载偏好：自定义下载目录。
///
/// 空字符串表示用各平台的默认位置（见 `download/download_paths.dart`）。
/// 切换目录不搬移旧内容：下载页会扫描「默认 + 自定义」两个已知根目录合并展示。
final ValueNotifier<String> customDownloadDirNotifier =
    ValueNotifier<String>('');

const String _kCustomDirKey = 'download.customDir.v1';

/// 启动时恢复下载偏好（在 runApp 前调用）。
Future<void> loadDownloadPrefs() async {
  try {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    customDownloadDirNotifier.value =
        prefs.getString(_kCustomDirKey) ?? '';
  } catch (_) {
    // 偏好读不出来不影响使用：按默认值处理。
  }
}

Future<void> saveCustomDownloadDir(String dir) async {
  customDownloadDirNotifier.value = dir;
  try {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCustomDirKey, dir);
  } catch (_) {
    // 落盘失败不影响本次会话状态。
  }
}

/// 下载偏好快照（供 UI 读取，避免直接触碰 notifier）。
@immutable
class DownloadPrefs {
  const DownloadPrefs({required this.customDir});

  final String customDir;

  static const DownloadPrefs defaults = DownloadPrefs(customDir: '');

  DownloadPrefs copyWith({String? customDir}) =>
      DownloadPrefs(customDir: customDir ?? this.customDir);

  Map<String, dynamic> toJson() => <String, dynamic>{'customDir': customDir};

  static DownloadPrefs fromJson(Map<String, dynamic> json) => DownloadPrefs(
        customDir: json['customDir'] is String
            ? json['customDir'] as String
            : '',
      );

  String encode() => jsonEncode(toJson());

  static DownloadPrefs decode(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return DownloadPrefs.fromJson(decoded);
      }
    } catch (_) {}
    return defaults;
  }
}
