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

/// 空格播放/暂停的按键归属：
///
/// 焦点停在播放/暂停按钮上时，空格会被两条路径各处理一次
/// （HardwareKeyboard 处理器 + 焦点链的 ActivateIntent），
/// 表现为「按空格播一下就停、再按又播一下就停」。
/// 修复后一次按键只切一次状态。
void main() {
  final Drama drama = mockFeatured.first;
  late List<FakePlatformPlayer> created;

  setUp(() {
    created = <FakePlatformPlayer>[];
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  Future<void> pumpPlayer(
    WidgetTester tester, {
    required Size size,
  }) async {
    tester.view.physicalSize = size;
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

  testWidgets('桌面：焦点在播放按钮上，空格一次只切一次', (
    WidgetTester tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await pumpPlayer(tester, size: const Size(1280, 720));
      final FakePlatformPlayer player = created.last;
      expect(player.state.playing, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(
        player.calls.where((String c) => c == 'pause'),
        hasLength(1),
        reason: '一次空格只该触发一次暂停',
      );
      expect(player.state.playing, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(player.calls.where((String c) => c == 'play'), hasLength(2));
      expect(player.state.playing, isTrue, reason: '第二次空格应恢复播放');
      expect(tester.takeException(), isNull);

      // 放掉控制层自动隐藏等计时器，否则测试结束会报 timersPending。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('移动端竖屏：底部没有播放按钮时，空格仍由键盘处理器接管', (
    WidgetTester tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      await pumpPlayer(tester, size: const Size(390, 844));
      final FakePlatformPlayer player = created.last;

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(player.state.playing, isFalse);
      expect(player.calls.where((String c) => c == 'pause'), hasLength(1));

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(player.state.playing, isTrue);
      expect(player.calls.where((String c) => c == 'play'), hasLength(2));
      expect(tester.takeException(), isNull);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
