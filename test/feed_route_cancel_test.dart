import 'package:apexduanju/app_state/route_observer.dart';
import 'package:apexduanju/data/repository/mock_repositories.dart';
import 'package:apexduanju/player/player_environment.dart';
import 'package:apexduanju/player/sleep_timer.dart';
import 'package:apexduanju/providers/data_providers.dart';
import 'package:apexduanju/screens/player_screen.dart';
import 'package:apexduanju/screens/watch_feed_screen.dart';
import 'package:apexduanju/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_clock.dart';
import 'support/fake_platform_player.dart';

/// 生产同构的「看剧」测试：MaterialApp 必须挂 [routeObserver]。
///
/// 信息流靠 RouteAware 的 didPushNext / didPopNext 做取消与恢复；原 sleep
/// 测试的宿主没挂 observer，路由覆盖这条链路根本没被跑到，也就漏掉了
/// 「释放时 _loading 不复位」和「开流回包后仍在后台起播」两个问题。
void main() {
  late FakeClock clock;
  late List<FakePlatformPlayer> created;

  setUp(() {
    clock = FakeClock();
    created = <FakePlatformPlayer>[];
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  PlayerEnvironment environment() {
    return PlayerEnvironment(
      now: clock.now,
      platformPlayerFactory: () {
        final FakePlatformPlayer player = FakePlatformPlayer();
        created.add(player);
        return player;
      },
    );
  }

  Future<void> pumpFeed(WidgetTester tester) async {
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
        child: MaterialApp(
          theme: AppTheme.light,
          navigatorObservers: <NavigatorObserver>[routeObserver],
          home: WatchFeedScreen(environment: environment()),
        ),
      ),
    );
  }

  Future<void> settle(WidgetTester tester, [int rounds = 12]) async {
    for (int i = 0; i < rounds; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    await tester.pumpAndSettle();
  }

  /// 此刻真正在出声的播放器。
  List<FakePlatformPlayer> audible() => created
      .where((FakePlatformPlayer p) => p.state.playing && !p.disposed)
      .toList(growable: false);

  testWidgets('定时关闭返回后，点画面仍能重新开始（取消链不卡死加载态）', (
    WidgetTester tester,
  ) async {
    await pumpFeed(tester);
    // 只推进 0.5s：信息流还在解析，播放页盖上来时 _loading 仍是 true。
    for (int i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(created, isEmpty, reason: '预览还在解析，没有播放器');

    await tester.tap(find.text('看全集'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await settle(tester);
    expect(find.byType(PlayerScreen), findsOneWidget);

    // 定时关闭：到点退页，信息流保持安静。
    await tester.tapAt(tester.getCenter(find.byType(PlayerScreen)));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.byTooltip('定时关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('15分钟'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    clock.advance(const Duration(minutes: 15));
    await tester.pump(SleepTimer.tickInterval);
    await tester.pumpAndSettle();
    expect(find.byType(PlayerScreen), findsNothing);
    expect(audible(), isEmpty, reason: '定时关闭后信息流不能自己接着出声');

    // 用户点画面：必须能重新起播。_loading 没在释放时复位就永远点不动。
    created.clear();
    await tester.tap(find.byType(WatchFeedScreen));
    await settle(tester);
    expect(audible(), isNotEmpty, reason: '返回后点画面应能重新播放');
    expect(tester.takeException(), isNull);
  });

  testWidgets('开流回包时应用已在后台：不会在后台自己起播', (WidgetTester tester) async {
    await pumpFeed(tester);
    for (int i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(created, isEmpty, reason: '预览还在解析');

    // inactive：paused 会停掉帧调度，开流会卡在 endOfFrame 上测不到真实路径。
    // inactive 同样是「不在前台」，产物不应起播。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });

    // 解析 + 开流在「不在前台」期间完成：不能自己 play。
    await settle(tester);
    expect(created, isNotEmpty, reason: '播放器确实是在离开前台期间建出来的');
    expect(audible(), isEmpty, reason: '不在前台不能自动出声');
    expect(tester.takeException(), isNull);
  });
}
