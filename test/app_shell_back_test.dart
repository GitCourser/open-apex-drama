import 'package:apexduanju/app.dart';
import 'package:apexduanju/data/repository/mock_repositories.dart';
import 'package:apexduanju/providers/data_providers.dart';
import 'package:apexduanju/screens/watch_feed_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// 系统「返回」的两套语义：
///
/// - 遥控器 / 键鼠（traditional）：逐级收敛——内容区 → 导航 → 首页 → 退出；
/// - 触屏手机：直接交给系统，不能把焦点搬到导航上。后者会把
///   `WatchFeedScreen.active` 变成 false，看剧被无声暂停。
void main() {
  Future<void> pumpShell(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          catalogRepositoryProvider.overrideWithValue(MockCatalogRepository()),
          playbackRepositoryProvider.overrideWithValue(MockPlaybackRepository()),
          rankRepositoryProvider.overrideWithValue(MockRankRepository()),
        ],
        child: const ApexApp(),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    await tester.tap(find.text('看剧'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<WatchFeedScreen>(find.byType(WatchFeedScreen)).active,
      isTrue,
    );
  }

  bool feedActive(WidgetTester tester) =>
      tester.widget<WatchFeedScreen>(find.byType(WatchFeedScreen)).active;

  /// 看剧 active 后会去解析 mock 数据（带人为延迟）。收尾把这些计时器
  /// 走完，否则测试结束时会报「A Timer is still pending」。
  Future<void> drainFeedTimers(WidgetTester tester) async {
    for (int i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    await tester.pumpAndSettle();
  }

  testWidgets('触屏手机按返回不会把焦点搬到导航、看剧不被打断', (
    WidgetTester tester,
  ) async {
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTouch;
    addTearDown(() {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic;
    });
    await pumpShell(tester);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      isNot('nav2'),
      reason: '触屏返回不该把焦点搬到导航',
    );
    expect(feedActive(tester), isTrue, reason: '不能因为搬焦点把看剧暂停');
    await drainFeedTimers(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('遥控器按返回仍然逐级收敛到导航', (WidgetTester tester) async {
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic;
    });
    await pumpShell(tester);

    final bool handled = await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(handled, isTrue);
    expect(
      feedActive(tester),
      isFalse,
      reason: '遥控器返回把焦点收到导航，信息流随之停止',
    );
    await drainFeedTimers(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('遥控焦点停在导航时切回触屏，看剧不应继续被压着', (
    WidgetTester tester,
  ) async {
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic;
    });
    await pumpShell(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(feedActive(tester), isFalse, reason: '遥控器下焦点已收到导航');

    // 用户改用触摸：旧的导航焦点还在，但它不该继续暂停看剧。
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTouch;
    await tester.pumpAndSettle();

    expect(
      feedActive(tester),
      isTrue,
      reason: '输入模式切换后必须重建，不能沿用上一模式的暂停状态',
    );
    await drainFeedTimers(tester);
    expect(tester.takeException(), isNull);
  });
}
