import 'package:apexduanju/data/mock_data.dart';
import 'package:apexduanju/models/playback.dart';
import 'package:apexduanju/models/series_detail.dart';
import 'package:apexduanju/theme/app_theme.dart';
import 'package:apexduanju/widgets/drama_detail_desktop_body.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 电视遥控器在详情页的层级交接：季 →（快捷区间）→ 选集网格。
///
/// ≤30 集时只有一页，区间栏不渲染；此时季栏按 ↓ 必须直接落到选集网格，
/// 否则焦点交给一个没有挂到树上的节点，按键被吞掉、遥控器卡在季栏。
void main() {
  List<EpisodeInfo> makeEpisodes(int count) {
    return <EpisodeInfo>[
      for (int i = 1; i <= count; i++)
        EpisodeInfo(
          id: '${mockHero.id}-ep$i',
          seriesId: mockHero.id,
          number: i,
          title: '第$i集',
          playable: true,
        ),
    ];
  }

  List<SeasonInfo> makeSeasons(int count) {
    return <SeasonInfo>[
      for (int i = 1; i <= count; i++)
        SeasonInfo(
          seriesId: '${mockHero.id}-s$i',
          title: '第$i季',
          index: i,
          episodeCount: 12,
        ),
    ];
  }

  Future<void> pumpBody(
    WidgetTester tester, {
    required int episodeCount,
    required int seasonCount,
  }) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: SingleChildScrollView(
            child: DramaDetailDesktopBody(
              drama: mockHero,
              isFavorite: false,
              onToggleFavorite: () {},
              episodes: makeEpisodes(episodeCount),
              isLoadingEpisodes: false,
              fallbackEpisodes: episodeCount,
              selectedEpisode: 1,
              onSelectEpisode: (_) {},
              seasons: makeSeasons(seasonCount),
              selectedSeasonIndex: 0,
              onSelectSeason: (_) {},
              onPlay: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 取控件实际生效的焦点节点。
  ///
  /// 不能读 `Focus` widget 的 `focusNode`：InkWell 不传节点时它是 null，
  /// 真正的节点由内部 Focus 自己创建。[Focus.of] 拿到的才是那一个。
  FocusNode? nodeOf(WidgetTester tester, Finder finder) {
    final Iterable<Element> matches = finder.evaluate();
    if (matches.isEmpty) {
      return null;
    }
    return Focus.of(matches.first);
  }

  Future<void> focusOn(WidgetTester tester, Finder finder) async {
    final FocusNode? node = nodeOf(tester, finder);
    expect(node, isNotNull, reason: '找不到可聚焦节点');
    node!.requestFocus();
    await tester.pump();
    expect(node.hasFocus, isTrue);
  }

  bool hasFocus(WidgetTester tester, Finder finder) =>
      nodeOf(tester, finder)?.hasFocus ?? false;

  testWidgets('短季（≤30 集）季栏按 ↓ 直接落到第一集', (WidgetTester tester) async {
    await pumpBody(tester, episodeCount: 12, seasonCount: 1);

    // 只有一页：区间栏不该出现。
    expect(find.text('1-30'), findsNothing);
    await focusOn(tester, find.text('第1季'));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();

    expect(
      hasFocus(
        tester,
        find.descendant(of: find.byType(GridView), matching: find.text('1')),
      ),
      isTrue,
      reason: '↓ 应把焦点交给选集网格的第一集，而不是不存在的区间栏',
    );
    await tester.pumpAndSettle();
  });

  testWidgets('长季（>30 集）季栏 ↓ 先到区间栏，再 ↓ 到第一集', (WidgetTester tester) async {
    await pumpBody(tester, episodeCount: 45, seasonCount: 2);

    expect(find.text('1-30'), findsOneWidget);

    await focusOn(tester, find.text('第1季'));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(
      hasFocus(tester, find.text('1-30')),
      isTrue,
      reason: '有区间栏时 ↓ 先交还给区间栏',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(
      hasFocus(
        tester,
        find.descendant(of: find.byType(GridView), matching: find.text('1')),
      ),
      isTrue,
      reason: '区间栏 ↓ 交给当前页第一集',
    );
    await tester.pumpAndSettle();
  });

  testWidgets('换季后再按 ↓ 仍能落到新一季的第一集', (WidgetTester tester) async {
    await pumpBody(tester, episodeCount: 12, seasonCount: 2);

    await focusOn(tester, find.text('第2季'));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();

    expect(
      hasFocus(
        tester,
        find.descendant(of: find.byType(GridView), matching: find.text('1')),
      ),
      isTrue,
    );
    await tester.pumpAndSettle();
  });
}
