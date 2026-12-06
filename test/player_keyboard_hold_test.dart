import 'package:apexduanju/data/mock_data.dart';
import 'package:apexduanju/data/repository/mock_repositories.dart';
import 'package:apexduanju/models/drama.dart';
import 'package:apexduanju/player/player_environment.dart';
import 'package:apexduanju/providers/data_providers.dart';
import 'package:apexduanju/screens/player_screen.dart';
import 'package:apexduanju/theme/app_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_platform_player.dart';

/// 桌面 → 键的二义判定回归：点按 = 快进 5 秒，长按 = 临时倍速（松手恢复）。
///
/// widget 测试里 defaultTargetPlatform 默认是 Android，→ 键逻辑只在桌面
/// 注册，所以每个用例显式覆盖为 Windows。
void main() {
  final Drama drama = mockFeatured.first;
  late List<FakePlatformPlayer> created;

  setUp(() {
    created = <FakePlatformPlayer>[];
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  FakePlatformPlayer? currentPlayer() =>
      created.isEmpty ? null : created.last;

  /// 桌面环境下的用例执行器：widget 测试默认 Android，这里覆盖为 Windows
  /// 并保证用例结束前复位（foundation 的 invariant 检查先于 tearDown）。
  Future<void> runDesktop(
    WidgetTester tester,
    Future<void> Function() body,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  Future<void> pumpDesktopPlayer(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 720);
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
          home: PlayerScreen(
            drama: drama,
            environment: PlayerEnvironment(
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
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
  }

  testWidgets('点按 → 快进 5 秒，不进临时倍速', (WidgetTester tester) async {
    await runDesktop(tester, () async {
      await pumpDesktopPlayer(tester);
      final FakePlatformPlayer player = currentPlayer()!;

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 100));

      expect(player.calls, contains('seek:0:00:05.000000'));
      expect(player.calls.where((String c) => c.startsWith('rate:')),
          everyElement('rate:1.0'));
      // 放完预取下一集的延时定时器，避免「Timer still pending」。
      await tester.pump(const Duration(seconds: 3));
    });
  });

  testWidgets('长按 → 进入临时 2x，松手恢复原速', (WidgetTester tester) async {
    await runDesktop(tester, () async {
      await pumpDesktopPlayer(tester);
      final FakePlatformPlayer player = currentPlayer()!;

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      // 未过 450ms 阈值：不应提前进倍速，也不应提前快进。
      await tester.pump(const Duration(milliseconds: 200));
      expect(player.calls.where((String c) => c.startsWith('rate:')),
          everyElement('rate:1.0'));
      expect(player.calls.where((String c) => c.startsWith('seek:')), isEmpty);

      // 过阈值：临时 2x 生效，顶部提示出现。
      await tester.pump(const Duration(milliseconds: 400));
      expect(player.calls, contains('rate:2.0'));
      expect(find.text('2x 播放中'), findsOneWidget);

      // 松手：恢复用户原倍速（默认 1.0），提示消失。
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 100));
      final List<String> rates =
          player.calls.where((String c) => c.startsWith('rate:')).toList();
      expect(rates, contains('rate:2.0'));
      expect(rates.last, 'rate:1.0');
      expect(find.text('2x 播放中'), findsNothing);
      // 长按不产生快进。
      expect(player.calls.where((String c) => c.startsWith('seek:')), isEmpty);
    });
  });
}
