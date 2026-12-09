import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 应用内更新通道：稳定 / 预发布。
///
/// 稳定通道只收已转正的正式版；预发布通道额外收 GitHub prerelease
/// Release（版本号同为 vx.y.z，无后缀）。默认稳定。
enum UpdateChannel {
  stable('stable', '稳定', '更稳定'),
  prerelease('prerelease', '预发布', '更新及时，可能不稳定');

  const UpdateChannel(this.storageValue, this.label, this.description);

  /// SharedPreferences 里的存储值。
  final String storageValue;

  /// 界面展示名。
  final String label;

  /// 一句话说明，展示在通道选择项下方。
  final String description;

  static UpdateChannel parse(String? raw) {
    for (final UpdateChannel channel in UpdateChannel.values) {
      if (channel.storageValue == raw) {
        return channel;
      }
    }
    return UpdateChannel.stable;
  }
}

/// 当前更新通道（文件内 load/save + 顶层 notifier，与其它 app_state 一致）。
final ValueNotifier<UpdateChannel> updateChannelNotifier =
    ValueNotifier<UpdateChannel>(UpdateChannel.stable);

const String _kChannelKey = 'update.channel.v1';

/// 启动时恢复更新通道偏好（在 runApp 前调用）。
Future<void> loadUpdateChannel() async {
  try {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    updateChannelNotifier.value = UpdateChannel.parse(
      prefs.getString(_kChannelKey),
    );
  } catch (_) {
    // 偏好读不出来不影响使用：按默认稳定通道处理。
  }
}

Future<void> saveUpdateChannel(UpdateChannel channel) async {
  updateChannelNotifier.value = channel;
  try {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kChannelKey, channel.storageValue);
  } catch (_) {
    // 落盘失败不影响本次会话状态。
  }
}
