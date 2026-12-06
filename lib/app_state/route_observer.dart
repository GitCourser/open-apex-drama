import 'package:flutter/widgets.dart';

/// 全局路由观察者。
///
/// Flutter 不会因为当前页面被别的路由盖住就停下来——正在播放的视频会继续
/// 出声、继续跑流量。需要「被盖住时暂停、回到前台再继续」的页面实现
/// [RouteAware]，并订阅这个实例。
final RouteObserver<ModalRoute<void>> routeObserver =
    RouteObserver<ModalRoute<void>>();
