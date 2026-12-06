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
    double width = 1280,
  }) async {
    tester.view.physicalSize = Size(width, 900);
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

  /// 季多、宽度窄时季栏会折叠成「系列多季」下拉，展开后是季卡片网格。
  /// 展开的网格必须能用方向键走进去：外层 _DownTo 不能把网格里的 ↓ 抢走。
  /// 季卡片（网格里的那一份）；折叠标题上也有一份同名文字，必须排除。
  /// 展开后树里有两个 GridView：季卡片网格在前，分集网格在后。
  Finder seasonCard(int index) => find.descendant(
    of: find.byType(GridView).first,
    matching: find.text('第$index季'),
  );

  bool anySeasonFocused(WidgetTester tester, int count) {
    for (int i = 1; i <= count; i++) {
      if (hasFocus(tester, seasonCard(i))) {
        return true;
      }
    }
    return false;
  }

  Finder episodeFirst() => find.descendant(
    of: find.byType(GridView).last,
    matching: find.text('1'),
  );

  Future<void> expandSeasonBar(WidgetTester tester) async {
    await tester.tap(find.text('系列多季'));
    await tester.pumpAndSettle();
    expect(find.text('第8季'), findsOneWidget, reason: '展开后应看到季卡片网格');
  }

  testWidgets('折叠季栏展开后，↓ 从标题落进季卡片网格而不是分集', (
    WidgetTester tester,
  ) async {
    await pumpBody(
      tester,
      episodeCount: 12,
      seasonCount: 8,
      width: 1000,
    );
    await expandSeasonBar(tester);

    await focusOn(tester, find.text('系列多季'));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();

    expect(anySeasonFocused(tester, 8), isTrue, reason: '↓ 应进入季卡片网格');
    expect(hasFocus(tester, episodeFirst()), isFalse);
    await tester.pumpAndSettle();
  });

  testWidgets('展开的季卡片网格里方向键不会被外围 _DownTo 抢去分集', (
    WidgetTester tester,
  ) async {
    await pumpBody(
      tester,
      episodeCount: 12,
      seasonCount: 8,
      width: 1000,
    );
    await expandSeasonBar(tester);

    await focusOn(tester, seasonCard(1));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();

    expect(
      anySeasonFocused(tester, 8),
      isTrue,
      reason: '网格内 ↓ 仍应在季卡片之间移动',
    );
    expect(
      hasFocus(tester, episodeFirst()),
      isFalse,
      reason: '不能跳到分集网格',
    );
    await tester.pumpAndSettle();
  });
}
