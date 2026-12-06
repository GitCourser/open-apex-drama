import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 「电视遥控模式」开关：开启后遥控器 / 方向键操作时在当前焦点控件上
/// 绘制高亮描边（[FocusRingOverlay]），解决"按了遥控看不出选中在哪"。
///
/// 默认值策略（issue #88）：桌面键鼠有悬停与光标，默认关；安卓端首次
/// 启动时探测电视环境（Leanback / UiModeManager），是电视才默认开。
/// 用户手动切换过后以手动选择为准，探测不再覆盖。
final ValueNotifier<bool> tvControlModeNotifier = ValueNotifier<bool>(false);

/// 用户是否已经有过明确选择（手动切过开关）：决定探测能否自动开启。
bool _tvControlConfigured = false;

const String _kTvControlModeKey = 'tv.controlMode.v1';

/// 启动时恢复电视遥控偏好（在 runApp 前调用）。
Future<void> loadTvPrefs() async {
  try {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final Object? stored = prefs.get(_kTvControlModeKey);
    if (stored is bool) {
      _tvControlConfigured = true;
      tvControlModeNotifier.value = stored;
    }
  } catch (_) {
    // 偏好读不出来不影响使用：按默认值处理。
  }
}

/// 切换电视遥控模式：即时生效，并记住用户的选择。
Future<void> saveTvControlMode(bool enabled) async {
  tvControlModeNotifier.value = enabled;
  _tvControlConfigured = true;
  try {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kTvControlModeKey, enabled);
  } catch (_) {
    // 落盘失败不影响本次会话状态。
  }
}

/// 安卓电视环境下的首次自动开启；桌面端探测不通过，不会走到这里。
///
/// 只在用户从未手动选择过时生效，避免每次启动都把用户手动关掉的开关
/// 又打开。
Future<void> autoEnableTvControlOnTv() async {
  if (_tvControlConfigured) {
    return;
  }
  await saveTvControlMode(true);
}
