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
    Size size = const Size(1280, 720),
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

  testWidgets('手机 compact 布局没有播放键：控制层重显后 Space 仍能恢复', (
    WidgetTester tester,
  ) async {
    await pumpPlayer(tester, size: const Size(390, 844));
    final FakePlatformPlayer player = created.single;
    expect(player.state.playing, isTrue, reason: '预览已起播');
    // 移动端播放中 2 秒自动收起控制层：等它真的收起，再测 Space。
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(controlsOpacity(tester), 0, reason: '播放中控制层已自动收起');

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(player.state.playing, isFalse, reason: 'Space 应暂停');
    expect(controlsOpacity(tester), 1, reason: '暂停后控制层重显');
    // compact 布局底部没有播放/暂停按钮，焦点无处可落（手机接外接键盘）。
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      isNot('player.playPause'),
      reason: 'compact 布局不应有播放按钮焦点',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(player.state.playing, isTrue, reason: '控制层可见时 Space 也必须能恢复播放');
    expect(tester.takeException(), isNull);
  });

  testWidgets('电视宽屏：控制层可见时 OK 交给焦点播放键，只切换一次', (
    WidgetTester tester,
  ) async {
    await pumpPlayer(tester);
    final FakePlatformPlayer player = created.single;
    expect(player.state.playing, isTrue);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'player.playPause',
      reason: '控制层出现时焦点落在播放键上',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    expect(player.state.playing, isFalse, reason: 'OK 暂停一次');
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'player.playPause',
      reason: '控制层可见时焦点仍在播放键',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    expect(
      player.state.playing,
      isTrue,
      reason: 'OK 恢复一次：不能硬件层与焦点按钮各切一次',
    );
    expect(tester.takeException(), isNull);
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
