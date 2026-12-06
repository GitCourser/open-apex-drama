import 'dart:async';

import 'package:apexduanju/data/mock_data.dart';
import 'package:apexduanju/data/repository/mock_repositories.dart';
import 'package:apexduanju/player/player_environment.dart';
import 'package:apexduanju/providers/data_providers.dart';
import 'package:apexduanju/screens/player_screen.dart';
import 'package:apexduanju/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_platform_player.dart';

/// 遥控器 / 键盘在播放页的焦点交接：
///
/// 控制层收起时必须把焦点交回页面本身。`_playButtonFocus.unfocus()` 默认
/// 退回整个 FocusScope，[CallbackShortcuts] 所在的子树随之失焦，M / F /
/// Esc / 方向键就全部失灵——遥控器上表现为"收起控制栏后按键没反应"。
void main() {
  late List<FakePlatformPlayer> created;

  setUp(() {
    created = <FakePlatformPlayer>[];
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  Future<void> pumpPlayer(WidgetTester tester, {
    FakePlatformPlayer? backend,
    bool waitReady = true,
  }) async {
    tester.view.physicalSize = const Size(1280, 720);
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
              now: DateTime.now,
              platformPlayerFactory: () {
                final FakePlatformPlayer player = backend ?? FakePlatformPlayer();
                created.add(player);
                return player;
              },
            ),
          ),
        ),
      ),
    );
    for (int i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    if (waitReady) await tester.pumpAndSettle();
  }

  double controlsOpacity(WidgetTester tester) {
    return tester
        .widget<AnimatedOpacity>(find.byKey(const Key('player-controls')))
        .opacity;
  }

  testWidgets('开流设置等待期间退页，旧启动不能再发播放命令', (tester) async {
    final backend = _DelayedRatePlayer();
    await pumpPlayer(tester, backend: backend, waitReady: false);
    expect(backend.entered, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    final before = backend.calls.where((call) => call == 'play').length;
    backend.rateGate.complete();
    await tester.pumpAndSettle();
    expect(backend.calls.where((call) => call == 'play').length, before);
  });

  testWidgets('控制层自动收起后焦点回到页面，快捷键仍然有效', (WidgetTester tester) async {
    await pumpPlayer(tester);
    final FakePlatformPlayer player = created.single;

    // 控制层出现时焦点落在「播放 / 暂停」按钮上（遥控器按 OK 的直接对象）。
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'player.playPause',
    );

    final pageFocus = find.byWidgetPredicate((widget) =>
        widget is Focus && widget.focusNode?.debugLabel == 'player.page');
    expect(tester.widget<Focus>(pageFocus).skipTraversal, isTrue,
        reason: '页面只作隐藏控件后的焦点宿主，不能成为方向遍历的全屏落点');

    await player.play();
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(controlsOpacity(tester), 0, reason: '播放中控制层应已自动收起');

    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'player.page',
      reason: '收起后焦点应落回页面节点，而不是留在看不见的按钮上',
    );

    // M 只由 CallbackShortcuts 处理：焦点不在页面子树上时它不会响应。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
    await tester.pump();
    expect(player.state.volume, 0, reason: 'M 应静音');
  });
}

class _DelayedRatePlayer extends FakePlatformPlayer {
  final rateGate = Completer<void>();
  bool entered = false;

  @override
  Future<void> setRate(double rate) async {
    await super.setRate(rate);
    entered = true;
    await rateGate.future;
  }
}
