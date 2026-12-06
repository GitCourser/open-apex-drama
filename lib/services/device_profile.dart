import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 设备环境探测：目前只服务于「电视遥控模式」的默认值（issue #88）——
/// 区分安卓手机 / 平板（触屏）与安卓电视 / 盒子（遥控器）。
///
/// 判定用官方声明：Leanback 是 Android TV 认证设备的系统特性，杂牌盒子
/// 即使没过认证，`UiModeManager` 报的 TELEVISION 一般也兜得住；两者取 OR。
/// 三星 DeX 报 DESKTOP 不报 TELEVISION，手机接大屏不会误判。
const MethodChannel _deviceChannel = MethodChannel('apexduanju/device');

/// 当前是否安卓电视 / 盒子。桌面与 iOS 没有注册这个通道，一律 false。
Future<bool> detectTvEnvironment() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    final Object? isTv = await _deviceChannel.invokeMethod<Object>('isTv');
    return isTv == true;
  } on MissingPluginException {
    return false; // 通道没注册（老安装包 / 非电视壳）。
  } on PlatformException {
    return false; // 原生侧异常时不赌：按非电视处理。
  }
}
