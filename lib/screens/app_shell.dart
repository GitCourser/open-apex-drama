import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../providers/sync_providers.dart';
import '../services/update_mirror_probe.dart';
import '../services/update_prompt.dart';
import '../services/update_service.dart';
import '../theme/app_colors.dart';
import '../widgets/app_bottom_nav.dart';
import 'category_screen.dart';
import 'following_screen.dart';
import 'home_screen.dart';
import 'profile_screen.dart';
import 'watch_feed_screen.dart';

class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key});

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  static const int _followingIndex = 3;

  /// 宽窗断点：达到即用左侧导航栏（桌面），否则底部导航（移动端）。
  /// 手机竖屏宽度（含平板 1/2 分屏）远低于该值，行为不变。
  static const double _wideLayoutBreakpoint = 720;

  int _index = 0;
  FollowingTab _followingTab = FollowingTab.continueWatching;

  /// 导航条目的焦点节点：TV 端「返回」要把焦点逐级收回导航用。
  late final List<FocusNode> _navNodes = List<FocusNode>.generate(
    AppBottomNav.entries.length,
    (int i) => FocusNode(debugLabel: 'nav$i'),
  );

  /// 焦点是否停在导航上。为 true 时信息流停止播放（返回键回到导航即停播）。
  bool _navHasFocus = false;

  /// 当前是不是遥控器 / 键鼠在操作。
  ///
  /// 「返回逐级收敛」与「焦点停在导航就停播」只对这类输入成立；触屏手机上
  /// 返回应当直接交给系统，否则会把焦点搬到导航、看剧被无声暂停。
  /// 用输入模式判断而不是屏幕尺寸：手机也能接键盘 / 遥控器，电视也有触屏。
  bool get _remoteInput =>
      FocusManager.instance.highlightMode == FocusHighlightMode.traditional;

  @override
  void dispose() {
    FocusManager.instance.removeHighlightModeListener(_onHighlightModeChanged);
    for (final FocusNode node in _navNodes) {
      node.dispose();
    }
    super.dispose();
  }

  void _onHighlightModeChanged(FocusHighlightMode mode) {
    if (mounted) {
      setState(() {});
    }
  }

  void _onNavFocusChange(bool focused) {
    if (focused == _navHasFocus) {
      return;
    }
    setState(() => _navHasFocus = focused);
  }

  /// 「返回」逐级收敛：
  /// 内容区 → 导航 → 首页 → 交给系统退回桌面。
  ///
  /// 只对遥控器 / 键鼠生效；触屏手机返回直接交给系统（false），
  /// 不把焦点搬到导航上。
  bool _handleBack() {
    if (!_remoteInput) {
      return false;
    }
    if (!_navHasFocus) {
      _navNodes[_index].requestFocus();
      return true;
    }
    if (_index != 0) {
      _selectTab(0);
      _navNodes[0].requestFocus();
      return true;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    // 触屏与遥控器来回切换时要重建：否则上一次遥控留下的 _navHasFocus
    // 会一直压着信息流的 active，切回触屏后仍然是暂停状态。
    FocusManager.instance.addHighlightModeListener(_onHighlightModeChanged);
    // 启动默认检查更新：静默模式（失败/已是最新不提示，仅发现新版弹窗）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (UpdateService.isSupported) {
        _startupUpdateCheck();
      }
      if (WebDavSyncController.isSupported) {
        _startupAutoSync();
      }
    });
  }

  /// 启动时按同步方式补一次自动同步（provider 就绪后执行）。
  Future<void> _startupAutoSync() async {
    try {
      final WebDavSyncController controller = ref.read(
        webDavSyncProvider.notifier,
      );
      await ref.read(webDavSyncProvider.future);
      if (mounted) {
        controller.checkAutoSync();
      }
    } catch (_) {
      // 同步初始化失败不影响主流程。
    }
  }

  Future<void> _startupUpdateCheck() async {
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      if (!mounted) {
        return;
      }
      // 后台测速下载镜像，不阻塞启动和更新检查；结果供后续下载排序。
      unawaited(UpdateMirrorProbe.warmUp(currentVersion: info.version));
      await UpdatePrompt.check(context, currentVersion: info.version, silent: true);
    } catch (_) {
      // 插件未注册（测试环境）等情况：静默跳过。
    }
  }

  void _selectTab(int index) {
    if (index == _index) {
      return;
    }
    setState(() => _index = index);
  }

  void _openFollowing(FollowingTab tab) {
    setState(() {
      _index = _followingIndex;
      _followingTab = tab;
    });
  }

  void _openCategory() {
    setState(() => _index = 1);
  }

  @override
  Widget build(BuildContext context) {
    final AppColors colors = context.colors;
    final bool isDark = context.isDark;
    // 保活 WebDAV 同步控制器：应用启动即挂上变更监听与每日检查，
    // 不需要用户先打开同步设置页。
    if (WebDavSyncController.isSupported) {
      ref.watch(webDavSyncProvider);
    }
    final SystemUiOverlayStyle overlayStyle = SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
      statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: colors.navBar,
      systemNavigationBarIconBrightness: isDark
          ? Brightness.light
          : Brightness.dark,
    );

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final bool wide = constraints.maxWidth >= _wideLayoutBreakpoint;
          final Widget content = IndexedStack(
            index: _index,
            children: <Widget>[
              const HomeScreen(),
              const CategoryScreen(),
              // 焦点停在导航上时停播只对遥控器成立：触屏下 _navHasFocus
              // 可能是上一次遥控留下的，不能继续压着看剧的 active。
              WatchFeedScreen(
                active: _index == 2 && !(_remoteInput && _navHasFocus),
              ),
              FollowingScreen(
                selectedTab: _followingTab,
                onTabChanged: (FollowingTab tab) =>
                    setState(() => _followingTab = tab),
              ),
              ProfileScreen(
                onOpenFollowing: _openFollowing,
                onOpenCategory: _openCategory,
              ),
            ],
          );

          return PopScope(
            // 返回键做成 TV 的逐级收敛，退出桌面交给下面的 SystemNavigator。
            canPop: false,
            onPopInvokedWithResult: (bool didPop, Object? result) {
              if (didPop) {
                return;
              }
              if (!_handleBack()) {
                SystemNavigator.pop();
              }
            },
            child: Scaffold(
              backgroundColor: colors.page,
              body: wide
                  ? Row(
                      children: <Widget>[
                        AppSideNav(
                          index: _index,
                          onChanged: _selectTab,
                          focusNodes: _navNodes,
                          onNavFocusChange: _onNavFocusChange,
                        ),
                        Expanded(child: content),
                      ],
                    )
                  : content,
              bottomNavigationBar: wide
                  ? null
                  : AppBottomNav(
                      index: _index,
                      onChanged: _selectTab,
                      focusNodes: _navNodes,
                      onNavFocusChange: _onNavFocusChange,
                    ),
            ),
          );
        },
      ),
    );
  }
}
