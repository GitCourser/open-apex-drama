import 'dart:async';

import 'package:apexduanju/data/repository/mock_repositories.dart';
import 'package:apexduanju/player/player_environment.dart';
import 'package:apexduanju/providers/data_providers.dart';
import 'package:apexduanju/screens/watch_feed_screen.dart';
import 'package:apexduanju/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_platform_player.dart';

void main() {
  testWidgets('加载中的预览滑走后不能启动播放', (tester) async {
    final pending = Completer<void>();
    final old = _DelayedOpenPlayer(pending.future);
    final players = await _mountFeed(tester, old);
    expect(old.calls.any((call) => call.startsWith('open:')), isTrue);

    await tester.tapAt(const Offset(195, 320));
    await tester.pump();
    await _swipeNext(tester);
    expect(players[1].state.playing, isTrue);

    pending.complete();
    await _advance(tester);

    expect(old.calls, isNot(contains('play')));
    expect(old.disposed, isTrue);
    expect(players[1].state.playing, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换到已预加载的下一页时先静音旧页', (tester) async {
    final mute = Completer<void>();
    final old = _DelayedMutePlayer();
    final players = await _mountFeed(tester, old);
    expect(old.state.playing, isTrue);
    expect(players, hasLength(2));
    final next = players[1];
    expect(next.state.playing, isFalse);
    old.nextMute = mute.future;

    await _swipeNext(tester);
    expect(next.state.playing, isFalse);

    mute.complete();
    await _advance(tester);

    expect(old.state.playing, isFalse);
    expect(next.state.playing, isTrue);
    expect(tester.takeException(), isNull);
  });
}

Future<List<FakePlatformPlayer>> _mountFeed(
  WidgetTester tester,
  FakePlatformPlayer first,
) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final players = <FakePlatformPlayer>[];
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        catalogRepositoryProvider.overrideWithValue(MockCatalogRepository()),
        playbackRepositoryProvider.overrideWithValue(MockPlaybackRepository()),
      ],
      child: MaterialApp(
        theme: AppTheme.light,
        home: WatchFeedScreen(
          environment: PlayerEnvironment(
            platformPlayerFactory: () {
              final player = players.isEmpty ? first : FakePlatformPlayer();
              players.add(player);
              return player;
            },
          ),
        ),
      ),
    ),
  );
  await _advance(tester);
  return players;
}

Future<void> _swipeNext(WidgetTester tester) async {
  await tester.fling(find.byType(PageView), const Offset(0, -720), 1800);
  await _advance(tester);
  final page = tester.widget<PageView>(find.byType(PageView));
  expect(page.controller!.page, 1);
}

Future<void> _advance(WidgetTester tester) async {
  for (int i = 0; i < 24; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

class _DelayedOpenPlayer extends FakePlatformPlayer {
  _DelayedOpenPlayer(this.pending);

  final Future<void> pending;

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    await super.open(playable, play: play);
    await pending;
  }
}

class _DelayedMutePlayer extends FakePlatformPlayer {
  Future<void>? nextMute;

  @override
  Future<void> setVolume(double volume) async {
    if (volume == 0) {
      final pending = nextMute;
      nextMute = null;
      await pending;
    }
    await super.setVolume(volume);
  }
}
