import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 让轮播能被方向键左右切页。
///
/// 只在自己持有焦点时接管 ←/→：焦点在轮播里的卡片上时，按键会先冒泡到这里，
/// 不判断 `hasPrimaryFocus` 就会把卡片上的左右键吞掉并翻页——用户表现为
/// "方向键一按，页面跑了"。
///
/// 独立成公开组件是为了能在桌面测试宿主上直接验证这段键盘处理：
/// 首页轮播只在移动端渲染（`HomeScreen` 按 `dart:io` 的 Platform 判平台），
/// 桌面 / Linux CI 上整页里根本不存在 PageView。
class CarouselKeyHandler extends StatefulWidget {
  const CarouselKeyHandler({
    super.key,
    required this.controller,
    required this.count,
    required this.child,
  });

  final PageController controller;
  final int count;
  final Widget child;

  @override
  State<CarouselKeyHandler> createState() => _CarouselKeyHandlerState();
}

class _CarouselKeyHandlerState extends State<CarouselKeyHandler> {
  void _step(int direction) {
    final PageController c = widget.controller;
    if (!c.hasClients) {
      return;
    }
    final int from = c.page?.round() ?? 0;
    final int target = (from + direction).clamp(0, widget.count - 1);
    if (target == from) {
      return;
    }
    c.animateToPage(
      target,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOutCubic,
    );
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    // 只在自己持有焦点时接管：焦点在轮播里的卡片上时，按键会先冒泡到这里，
    // 不判断 PrimaryFocus 就会把卡片上的左右键吞掉并翻走页面。
    if (!node.hasPrimaryFocus) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _step(-1);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      _step(1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return Focus(onKeyEvent: _onKey, child: widget.child);
  }
}
