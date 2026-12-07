import 'package:apexduanju/data/mock_data.dart';
import 'package:apexduanju/data/repository/mock_repositories.dart';
import 'package:apexduanju/player/player_environment.dart';
import 'package:apexduanju/providers/data_providers.dart';
import 'package:apexduanju/screens/player_screen.dart';
import 'package:apexduanju/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_clock.dart';
import 'support/fake_platform_player.dart';

/// 竖屏播放横屏片源：画面下方黑边右侧常驻一个「全屏」入口。
///
/// - 片源比画面宽（横屏片源）时出现，且不随控制层自动隐藏；
/// - 片源本身是竖的（画面铺满）时不出现——没有黑边可放，也不需要提示。
void main() {
  late List<FakePlatformPlayer> created;

  setUp(() {
    created = <FakePlatformPlayer>[];
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  /// mock 仓库带人为延迟，开流前还要等一帧再等 350ms：推进足够的时间。
  Future<void> settle(WidgetTester tester) async {
    for (int i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    await tester.pumpAndSettle();
  }

  Future<void> pumpPlayer(WidgetTester tester, {Size? size}) async {
    tester.view.physicalSize = size ?? const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          catalogRepositoryProvider.overrideWithValue(MockCatalogRepository()),
          playbackRepositoryProvider.overrideWithValue(
            MockPlaybackRepository(),
          ),
          rankRepositoryProvider.overrideWithValue(MockRankRepository()),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          home: PlayerScreen(
            drama: mockHero,
            environment: PlayerEnvironment(
              now: FakeClock().now,
              platformPlayerFactory: () {
                final FakePlatformPlayer player = FakePlatformPlayer();
                created.add(player);
                return player;
              },
            ),
          ),
        ),
      ),
    );
    await settle(tester);
  }

  final Finder hint = find.byKey(const Key('portrait-fullscreen-hint'));

  testWidgets('横屏片源竖屏播放时显示全屏入口，点它进全屏', (WidgetTester tester) async {
    await pumpPlayer(tester);
    created.single.emitVideoSize(1280, 720);
    // 尺寸走 stream → setState，需要再等一帧才会重建出入口。
    await tester.pumpAndSettle();

    expect(hint, findsOneWidget);
    // 入口常驻：控制层自动收起后仍然在。
    await created.single.play();
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(
      tester
          .widget<AnimatedOpacity>(find.byKey(const Key('player-controls')))
          .opacity,
      0,
      reason: '控制层应已自动收起',
    );
    expect(hint, findsOneWidget, reason: '全屏入口不随控制层隐藏');

    await tester.tap(hint);
    await settle(tester);
    expect(find.byTooltip('退出全屏'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('竖屏片源不显示全屏入口', (WidgetTester tester) async {
    await pumpPlayer(tester);
    created.single.emitVideoSize(720, 1280);
    await tester.pumpAndSettle();

    expect(hint, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('横屏手机不显示该入口（横屏已有底部全屏按钮）', (WidgetTester tester) async {
    await pumpPlayer(tester, size: const Size(844, 390));
    created.single.emitVideoSize(1280, 720);
    await tester.pumpAndSettle();

    expect(hint, findsNothing);
    expect(tester.takeException(), isNull);
  });
}
