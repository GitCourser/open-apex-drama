import 'package:apexduanju/data/mock_data.dart';
import 'package:apexduanju/data/repository/mock_repositories.dart';
import 'package:apexduanju/models/drama.dart';
import 'package:apexduanju/player/player_environment.dart';
import 'package:apexduanju/providers/data_providers.dart';
import 'package:apexduanju/screens/player_screen.dart';
import 'package:apexduanju/theme/app_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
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

  testWidgets('长按期间指示器时间随实际进度刷新', (WidgetTester tester) async {
    await runDesktop(tester, () async {
      await pumpDesktopPlayer(tester);
      final FakePlatformPlayer player = currentPlayer()!;

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('2x 播放中'), findsOneWidget);
      // 长按起点 position=0，指示器此时应显示 00:00 / 02:00
      // （假播放器剧集固定 2 分钟；控制栏里裸的 00:00 是别的文本）。
      expect(find.text('00:00 / 02:00'), findsOneWidget);

      // 播放位置前进：指示器必须跟上，而不是停在长按起点（issue #88）。
      player.tickPosition(const Duration(seconds: 7));
      await tester.pump();
      expect(find.text('00:07 / 02:00'), findsOneWidget);
      expect(find.text('00:00 / 02:00'), findsNothing);

      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 100));
      // 放完预取下一集的延时定时器，避免「Timer still pending」。
      await tester.pump(const Duration(seconds: 3));
    });
  });

  testWidgets('音量条聚焦时长按 → 仍进临时倍速，不拉高音量', (WidgetTester tester) async {
    await runDesktop(tester, () async {
      await pumpDesktopPlayer(tester);
      final FakePlatformPlayer player = currentPlayer()!;

      // 桌面靠鼠标移动唤出控制栏，音量条只随控制栏一起构建。
      final TestGesture mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(const Offset(640, 360));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      // 音量条初始值 1.0，进度条此刻是 0.0，以此区分两条 Slider。
      final Finder volumeSlider = find.byWidgetPredicate(
        (Widget w) => w is Slider && w.value == 1.0,
      );
      expect(volumeSlider, findsOneWidget);
      final Slider slider = tester.widget<Slider>(volumeSlider);
      slider.focusNode!.requestFocus();
      await tester.pump();

      final int volumeCallsBefore = player.calls
          .where((String c) => c.startsWith('volume:'))
          .length;

      // 长按 →：焦点链上的音量条必须放行给页面的长按判定。
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 500));
      expect(player.calls, contains('rate:2.0'));
      expect(find.text('2x 播放中'), findsOneWidget);
      // 不再有新的音量写入（拉到最满就是一串 volume: 调用）。
      expect(
        player.calls.where((String c) => c.startsWith('volume:')).length,
        volumeCallsBefore,
      );

      // 松手恢复，音量依旧没动过。
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.calls.where((String c) => c.startsWith('volume:')).length,
          volumeCallsBefore);
      // 放完预取下一集的延时定时器，避免「Timer still pending」。
      await tester.pump(const Duration(seconds: 3));
    });
  });
}
