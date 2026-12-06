import 'package:apexduanju/widgets/carousel_key_handler.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 顶部轮播的左右方向键：只有轮播自己持有焦点时才翻页。
///
/// 焦点在轮播里的卡片上时，按键会先冒泡到轮播的 Focus；不判断
/// `hasPrimaryFocus` 就会把卡片上的左右键吞掉并翻页——用户表现为
/// "方向键一按，页面跑了"。
///
/// 这里直接挂真实的 [CarouselKeyHandler]：首页轮播只在移动端渲染
/// （`HomeScreen` 用 `dart:io` 的 Platform 判平台），桌面 / Linux CI 的
/// 整页测试里根本没有 PageView，所以不能靠首页做这条回归。
void main() {
  late PageController controller;

  setUp(() {
    controller = PageController();
  });

  tearDown(() {
    controller.dispose();
  });

  Future<void> pumpCarousel(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 320,
              height: 240,
              child: CarouselKeyHandler(
                controller: controller,
                count: 3,
                child: PageView.builder(
                  controller: controller,
                  itemCount: 3,
                  itemBuilder: (BuildContext context, int index) {
                    return InkWell(
                      onTap: () {},
                      child: Center(child: Text('卡片 $index')),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder card(int index) => find.text('卡片 $index');

  /// 轮播外层 Focus 的节点（PageView 的最近 Focus 祖先）。
  FocusNode handlerNode(WidgetTester tester) =>
      Focus.of(tester.element(find.byType(PageView)));

  testWidgets('轮播自己持有焦点时，左右键翻页', (WidgetTester tester) async {
    await pumpCarousel(tester);
    final FocusNode node = handlerNode(tester);
    node.requestFocus();
    await tester.pump();
    expect(node.hasPrimaryFocus, isTrue, reason: '焦点应停在轮播上');
    expect(controller.page, 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(controller.page, 1, reason: '轮播持有焦点时 → 应翻到下一页');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(controller.page, 0, reason: '← 应翻回上一页');

    // 首页再按 ← 已是边界：不能越界，也不能抛异常。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(controller.page, 0, reason: '已在第一页时 ← 不越界');
    expect(tester.takeException(), isNull);
  });

  testWidgets('焦点在轮播卡片上时，左右键不会让轮播翻页', (
    WidgetTester tester,
  ) async {
    await pumpCarousel(tester);
    final FocusNode cardNode = Focus.of(tester.element(card(0)));
    cardNode.requestFocus();
    await tester.pump();
    expect(cardNode.hasPrimaryFocus, isTrue, reason: '焦点应已在卡片上');
    expect(handlerNode(tester).hasPrimaryFocus, isFalse);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();

    expect(controller.page, 0, reason: '焦点在子卡片上时轮播不能翻页');
    expect(
      FocusManager.instance.primaryFocus,
      same(cardNode),
      reason: '按键不能被轮播吞掉，焦点仍留在卡片上',
    );
    expect(tester.takeException(), isNull);
  });
}
