import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'app_state/appearance.dart';
import 'app_state/route_observer.dart';
import 'screens/app_shell.dart';
import 'theme/app_theme.dart';
import 'widgets/focus_ring_overlay.dart';

class ApexApp extends StatelessWidget {
  const ApexApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: appearanceMode,
      builder: (BuildContext context, ThemeMode mode, _) => MaterialApp(
        title: 'ApexDrama',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light,
        darkTheme: AppTheme.dark,
        themeMode: mode,
        // 桌面默认不允许鼠标拖动列表（横向列表在 Windows 上因此完全
        // 滑不动，如详情页季选择行）；放开鼠标拖拽，移动端无感。
        scrollBehavior: const MaterialScrollBehavior().copyWith(
          dragDevices: <PointerDeviceKind>{
            PointerDeviceKind.touch,
            PointerDeviceKind.mouse,
            PointerDeviceKind.stylus,
            PointerDeviceKind.trackpad,
          },
        ),
        navigatorObservers: <NavigatorObserver>[routeObserver],
        // 统一绘制焦点评标：这套界面按触屏设计，InkWell 的焦点高亮会被
        // 不透明封面图盖住，远程操作时完全看不出当前在哪。
        builder: (BuildContext context, Widget? child) =>
            FocusRingOverlay(child: child ?? const SizedBox.shrink()),
        home: const AppShell(),
      ),
    );
  }
}
