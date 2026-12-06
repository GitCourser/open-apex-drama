import 'package:apexduanju/app_state/tv_prefs.dart';
import 'package:apexduanju/theme/app_theme.dart';
import 'package:apexduanju/widgets/focus_ring_overlay.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 全局焦点描边的硬要求：
///
/// - 焦点控件滚动后描边要跟着走（原来只在焦点变化时量一次，坐标会停在原处）；
/// - 触屏交互不该被强制高亮；
/// - 文本输入自己会画光标，不额外描边；
/// - 只受「电视遥控模式」开关控制（issue #88），不再看平台写死。
void main() {
  const Key buttonKey = Key('ring-target');

  setUp(() {
    // 默认自动策略在测试平台（安卓）下是 touch，描边本来就不该出现。
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    // 旧用例默认描边可用：全局开关出厂是关的，这里临时打开，结束恢复。
    tvControlModeNotifier.value = true;
  });

  tearDown(() {
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.automatic;
    tvControlModeNotifier.value = false;
  });

  /// 描边组件读的开关来源可注入：这里统一用本地 notifier，不碰全局。
  Widget app(Widget home, {ValueListenable<bool>? tvControlEnabled}) {
    return MaterialApp(
      theme: AppTheme.light,
      builder: (BuildContext context, Widget? child) => FocusRingOverlay(
        tvControlEnabled: tvControlEnabled,
        child: child ?? const SizedBox.shrink(),
      ),
      home: home,
    );
  }

  Future<void> pumpScrollable(
    WidgetTester tester,
    Widget child, {
    ScrollController? controller,
    ValueListenable<bool>? tvControlEnabled,
  }) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      app(
        Scaffold(
          body: ListView(
            controller: controller,
            children: <Widget>[child, const SizedBox(height: 1600)],
          ),
        ),
        tvControlEnabled: tvControlEnabled,
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder ringPainter() {
    return find.byWidgetPredicate(
      (Widget widget) =>
          widget is CustomPaint &&
          widget.painter.runtimeType.toString() == '_FocusRingPainter',
    );
  }

  Rect? ringRect(WidgetTester tester) {
    final Finder finder = ringPainter();
    if (finder.evaluate().isEmpty) {
      return null;
    }
    final CustomPaint paint = tester.widget<CustomPaint>(finder);
    return (paint.painter as dynamic).rect as Rect;
  }

  testWidgets('焦点控件滚动后描边跟着移动', (WidgetTester tester) async {
    final ScrollController controller = ScrollController();
    addTearDown(controller.dispose);
    await pumpScrollable(
      tester,
      ElevatedButton(
        key: buttonKey,
        onPressed: () {},
        child: const Text('目标'),
      ),
      controller: controller,
    );

    Focus.of(tester.element(find.text('目标'))).requestFocus();
    await tester.pumpAndSettle();

    expect(ringRect(tester), isNotNull);
    // 描边画在焦点节点自己的 RenderBox 上（比按钮外框略内缩几个像素），
    // 所以比较的是它与按钮的相对位置，而不是绝对相等。
    final double gap = ringRect(tester)!.top -
        tester.getTopLeft(find.byKey(buttonKey)).dy;

    controller.jumpTo(24);
    await tester.pumpAndSettle();

    final double movedTo = tester.getTopLeft(find.byKey(buttonKey)).dy;
    expect(movedTo, lessThan(-10), reason: '控件应已往上滚了一截');
    expect(
      ringRect(tester)!.top,
      closeTo(movedTo + gap, 1),
      reason: '描边必须跟着滚动后的位置，而不是停在旧坐标',
    );
  });

  testWidgets('非滚动位移和窗口变化后描边跟随，空闲时不主动调度帧', (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final offset = ValueNotifier<double>(0);
    addTearDown(offset.dispose);
    await tester.pumpWidget(app(Scaffold(
      body: Center(child: ValueListenableBuilder<double>(
        valueListenable: offset,
        builder: (_, value, child) => Transform.translate(
          offset: Offset(0, value), child: child,
        ),
        child: ElevatedButton(
          key: buttonKey, onPressed: () {}, child: const Text('目标'),
        ),
      )),
    )));
    Focus.of(tester.element(find.text('目标'))).requestFocus();
    await tester.pumpAndSettle();
    final original = ringRect(tester)!;
    offset.value = 40;
    await tester.pumpAndSettle();
    expect(ringRect(tester)!.top, closeTo(original.top + 40, 1));
    tester.view.physicalSize = const Size(400, 800);
    await tester.pumpAndSettle();
    expect(ringRect(tester)!.top, closeTo(original.top + 140, 1));
    expect(tester.binding.hasScheduledFrame, isFalse,
        reason: '观察已渲染的帧不能让空闲界面持续刷新');
  });

  testWidgets('切到触屏交互后收回焦点描边', (WidgetTester tester) async {
    await pumpScrollable(
      tester,
      ElevatedButton(
        key: buttonKey,
        onPressed: () {},
        child: const Text('目标'),
      ),
    );

    final FocusNode node = Focus.of(tester.element(find.text('目标')));
    node.requestFocus();
    await tester.pumpAndSettle();
    expect(ringPainter(), findsOneWidget, reason: '遥控器 / 键鼠下要显示');

    // 手指按下按钮会切到 touch 模式；这里直接切策略，走同一条通知链路。
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTouch;
    await tester.pumpAndSettle();
    expect(
      FocusManager.instance.highlightMode,
      FocusHighlightMode.touch,
      reason: '策略切换后模式应变成 touch',
    );
    expect(ringPainter(), findsNothing);
  });

  testWidgets('输入框聚焦时不画焦点描边', (WidgetTester tester) async {
    await pumpScrollable(tester, const TextField());

    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();

    expect(FocusManager.instance.primaryFocus?.context, isNotNull);
    expect(ringPainter(), findsNothing, reason: '输入框只显示自己的光标');
  });

  testWidgets('电视遥控模式关闭时不画描边（桌面端默认关）', (WidgetTester tester) async {
    final ValueNotifier<bool> enabled = ValueNotifier<bool>(false);
    addTearDown(enabled.dispose);
    await pumpScrollable(
      tester,
      ElevatedButton(
        key: buttonKey,
        onPressed: () {},
        child: const Text('目标'),
      ),
      tvControlEnabled: enabled,
    );

    Focus.of(tester.element(find.text('目标'))).requestFocus();
    await tester.pumpAndSettle();

    expect(
      ringPainter(),
      findsNothing,
      reason: '开关关闭时无论什么平台都不画描边（issue #88）',
    );
  });

  testWidgets('电视遥控模式开启后聚焦控件画描边', (WidgetTester tester) async {
    final ValueNotifier<bool> enabled = ValueNotifier<bool>(true);
    addTearDown(enabled.dispose);
    await pumpScrollable(
      tester,
      ElevatedButton(
        key: buttonKey,
        onPressed: () {},
        child: const Text('目标'),
      ),
      tvControlEnabled: enabled,
    );

    Focus.of(tester.element(find.text('目标'))).requestFocus();
    await tester.pumpAndSettle();

    expect(ringPainter(), findsOneWidget, reason: '遥控器场景需要可见焦点');
    // 运行中把开关关掉要立即生效，不用等焦点再变。
    enabled.value = false;
    await tester.pumpAndSettle();
    expect(ringPainter(), findsNothing, reason: '切换开关应即时生效');
  });
}
