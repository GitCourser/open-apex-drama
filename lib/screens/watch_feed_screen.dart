import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../app_state/feed_prefs.dart';
import '../data/mock_data.dart';
import '../data/recommend_rotation.dart';
import '../models/drama.dart';
import '../models/playback.dart';
import '../player/player_environment.dart';
import '../player/video_output.dart';
import '../providers/data_providers.dart';
import '../theme/app_colors.dart';
import '../widgets/watch_feed_page.dart';
import 'player_screen.dart';

/// 「看剧」Tab：全屏竖向推荐流，当前剧自动播放，下一部提前预加载。
///
/// 封面只作为加载/解析失败时的兜底；正常情况直接播放第一集。
/// 「看全集」直接进入播放页，不经过作品详情页。
class WatchFeedScreen extends ConsumerStatefulWidget {
  const WatchFeedScreen({
    super.key,
    this.active = true,
    this.environment = PlayerEnvironment.live,
  });

  /// 当前 Tab 是否在前台。IndexedStack 会同时构建所有 Tab，
  /// 只有 active 时才解析/播放，避免启动即消耗解析额度。
  final bool active;

  /// 播放器依赖：时钟与播放器工厂（与播放页共用），widget 测试注入假实现。
  final PlayerEnvironment environment;

  @override
  ConsumerState<WatchFeedScreen> createState() => _WatchFeedScreenState();
}

class _FeedMedia {
  _FeedMedia({
    required this.dramaId,
    required this.player,
    required this.controller,
    required this.bundle,
    required this.stream,
    required this.episodeCount,
    this.probe,
  });

  final String dramaId;
  final Player player;

  /// 没有原生视频输出时为 null（见 [PlayerEnvironment.createPlayer]）。
  final VideoController? controller;
  final PlaybackBundle bundle;
  final StreamInfo stream;
  final int episodeCount;

  /// 这一路播放器的诊断探针（未启用诊断时为 null），随播放器释放。
  final PlayerProbe? probe;

  /// 首帧渲染完成前，页面继续盖封面，避免黑屏。
  bool ready = false;

  Future<void>? _disposal;

  Future<void> dispose() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    probe?.release();
    try {
      await player.setVolume(0);
    } catch (_) {}
    try {
      await player.stop();
    } catch (_) {}
    try {
      await player.dispose();
    } catch (_) {}
  }
}

class _WatchFeedScreenState extends ConsumerState<WatchFeedScreen> {
  static const HomeFeedKey _feedKey = HomeFeedKey('推荐');

  final PageController _controller = PageController();
  List<Drama> _feed = mockDramas;
  String _cursor = '';
  bool _hasMore = false;
  bool _initialized = false;
  bool _loadingMore = false;
  _FeedMedia? _current;
  _FeedMedia? _next;
  int _index = 0;
  int _loadToken = 0;
  bool _loading = false;
  bool _muted = false;
  bool _scheduledCurrent = false;
  bool _autoplayAllowed = false;
  int? _preloadingToken;
  Future<void> _audioCommands = Future<void>.value();

  /// 全屏播放页压在本页之上。`active` 只反映底部 Tab：播放页是盖在同一个
  /// Tab 上的路由，此时 `didUpdateWidget` 不会触发，信息流不会自己停。
  bool _playerOpen = false;

  /// 信息流此刻是否允许出声：Tab 在前台，且没有全屏播放页盖着。
  bool get _canPlay => widget.active && !_playerOpen;

  // 切页时先收回旧播放器的声音，再让当前页出声。
  Future<void> _queueAudio(Future<void> Function() command) {
    return _audioCommands = _audioCommands.then((_) => command()).catchError(
      (Object error, StackTrace stack) {
        _logFeedFailure(PlayerOpenFailure.exception);
      },
    );
  }

  Future<void> _retire(_FeedMedia? media) =>
      media == null ? Future<void>.value() : _queueAudio(media.dispose);

  bool _ownsAudio(_FeedMedia media) =>
      mounted &&
      _canPlay &&
      _autoplayAllowed &&
      identical(_current, media) &&
      media.ready &&
      _currentDrama()?.id == media.dramaId;

  Future<void> _playCurrent(_FeedMedia media) => _queueAudio(() async {
    if (!_ownsAudio(media)) return;
    await media.player.setVolume(_muted ? 0 : 100);
    if (_ownsAudio(media)) {
      await media.player.play();
    }
  });

  Future<void> _pause(_FeedMedia? media) async {
    await _queueAudio(() async {
      if (media == null) return;
      await media.player.setVolume(0);
      await media.player.pause();
    });
  }

  /// 首屏只有一页时静默补一页；置位后不再自动追加，交给滑到底触发。
  bool _prefetchedExtraPage = false;

  /// 解析失败的剧不再每帧重试，避免降级数据刷爆接口；用户点画面可手动重试。
  final Set<String> _failed = <String>{};

  /// 桌面端滚轮累计量与切页中标记：滚一格就整页切换，
  /// 动画期间丢弃后续输入，避免一次滚轮连切好几部。
  double _wheelAccum = 0;
  bool _stepping = false;

  /// 用 [defaultTargetPlatform] 而不是 [Platform.isWindows]：widget 测试里也能覆盖。
  bool get _isDesktop =>
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.linux;

  @override
  void initState() {
    super.initState();
    // 桌面端方向键整页切换。HardwareKeyboard 处理器先于焦点链，
    // PageView 自身不会再把 ↓ 当成一小段滚动。
    HardwareKeyboard.instance.addHandler(_handleKeyEvent);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleKeyEvent);
    _loadToken++;
    unawaited(_retire(_current));
    unawaited(_retire(_next));
    _controller.dispose();
    super.dispose();
  }

  /// 滚轮一格（约 100 像素）即切一部；触控板小增量会先累计再触发。
  void _handlePointerSignal(PointerSignalEvent event) {
    if (!_isDesktop || event is! PointerScrollEvent) {
      return;
    }
    _wheelAccum += event.scrollDelta.dy;
    if (_wheelAccum.abs() < 40) {
      return;
    }
    final int direction = _wheelAccum > 0 ? 1 : -1;
    _wheelAccum = 0;
    _stepPage(direction);
  }

  bool _handleKeyEvent(KeyEvent event) {
    if (!_isDesktop || !widget.active || event is! KeyDownEvent) {
      return false;
    }
    // 播放页、弹窗盖在上面时不抢按键。
    if (ModalRoute.of(context)?.isCurrent == false) {
      return false;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown ||
        event.logicalKey == LogicalKeyboardKey.pageDown) {
      _stepPage(1);
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp ||
        event.logicalKey == LogicalKeyboardKey.pageUp) {
      _stepPage(-1);
      return true;
    }
    return false;
  }

  void _stepPage(int direction) {
    if (_stepping || !_controller.hasClients) {
      return;
    }
    final int from = _controller.page?.round() ?? _index;
    final int target = (from + direction).clamp(0, _feed.length - 1);
    if (target == from) {
      return;
    }
    _stepping = true;
    unawaited(
      _controller
          .animateToPage(
            target,
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() => _stepping = false),
    );
  }

  @override
  void didUpdateWidget(covariant WatchFeedScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      final Drama? drama = _currentDrama();
      if (drama != null) {
        _failed.remove(drama.id);
        unawaited(_ensureCurrent(drama));
      }
    } else if (!widget.active && oldWidget.active) {
      _loadToken++;
      _loading = false;
      final _FeedMedia? preload = _next;
      _next = null;
      final _FeedMedia? current = _current;
      if (current?.ready == true) {
        unawaited(_pause(current));
      } else {
        _current = null;
        unawaited(_retire(current));
      }
      unawaited(_retire(preload));
    }
  }

  Drama? _currentDrama() {
    if (_feed.isEmpty) {
      return null;
    }
    return _feed[_index.clamp(0, _feed.length - 1)];
  }

  /// 把上次看过的那部之后的剧排到最前，进来就是「接着往下刷」；
  /// 记忆点不在本页（内容换过了）时按当天日期轮转，至少不会每次都从头开始。
  /// 只改顺序不改内容，分页游标仍指向真正的下一页。
  List<Drama> _rotateFeed(List<Drama> items) {
    final int at = items.indexWhere((Drama d) => d.id == feedLastSeriesId);
    final DateTime now = DateTime.now();
    final List<Drama> ordered = resumeFrom(
      items,
      lastIndex: at,
      fallbackSeed: 'feed-${now.year}-${now.month}-${now.day}',
    );
    debugPrint(
      '[watchFeed] n=${ordered.length} resumeAt=$at '
      '${ordered.take(3).map((Drama d) => d.title).join(' / ')}',
    );
    return ordered;
  }

  void _scheduleEnsureCurrent() {
    if (!_canPlay ||
        !_autoplayAllowed ||
        _feed.isEmpty ||
        _loading ||
        _scheduledCurrent) {
      return;
    }
    final Drama drama = _currentDrama()!;
    if (_current?.dramaId == drama.id || _failed.contains(drama.id)) {
      return;
    }
    _scheduledCurrent = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduledCurrent = false;
      if (!mounted || !_canPlay) {
        return;
      }
      unawaited(_ensureCurrent(drama));
    });
  }

  Future<void> _ensureCurrent(Drama drama) async {
    if (!_canPlay ||
        !_autoplayAllowed ||
        _currentDrama()?.id != drama.id ||
        _failed.contains(drama.id)) {
      return;
    }
    if (_current?.dramaId == drama.id && _current!.ready) {
      unawaited(_playCurrent(_current!));
      if (_next == null) {
        unawaited(_preloadNext());
      }
      return;
    }
    if (_loading && _current?.dramaId == drama.id) return;
    final int token = ++_loadToken;
    _loading = true;
    final _FeedMedia? oldCurrent = _current;
    final _FeedMedia? oldNext = _next;
    _current = null;
    _next = null;
    if (mounted) {
      setState(() {});
    }
    final Future<void> stoppedCurrent = _retire(oldCurrent);
    final Future<void> stoppedNext = _retire(oldNext);
    await stoppedCurrent;
    await stoppedNext;
    if (!mounted || token != _loadToken) return;

    final _FeedMedia? media = await _prepareMedia(drama);
    if (!mounted || token != _loadToken || !widget.active) {
      if (media != null) await media.dispose();
      return;
    }
    if (media == null) {
      _loading = false;
      _failed.add(drama.id);
      if (mounted) {
        setState(() {});
      }
      return;
    }
    // 先把 controller 挂到页面，让 Video 进树并建立 Surface；
    // 首帧完成前页面仍盖着封面。
    _current = media;
    _failed.remove(drama.id);
    if (mounted) {
      setState(() {});
    }
    final bool ok = await _openMedia(media);
    if (!mounted || token != _loadToken || !widget.active) {
      await _retire(media);
      return;
    }
    _loading = false;
    if (!ok) {
      _current = null;
      _failed.add(drama.id);
      await _retire(media);
      if (mounted) {
        setState(() {});
      }
      return;
    }
    media.ready = true;
    unawaited(_playCurrent(media));
    if (mounted) {
      setState(() {});
    }
    unawaited(_preloadNext());
    // 首屏往往只有一页（推荐频道第一页约八部），滑两下就到底会被当成没内容，
    // 这里在首条就绪后静默补一页；只补一次，之后交给滑到底触发。
    if (!_prefetchedExtraPage && _hasMore) {
      _prefetchedExtraPage = true;
      unawaited(_loadMore());
    }
  }

  Future<void> _preloadNext() async {
    if (!_canPlay ||
        !_autoplayAllowed ||
        _loading ||
        _preloadingToken == _loadToken) {
      return;
    }
    final int nextIndex = _index + 1;
    if (nextIndex < 0 || nextIndex >= _feed.length) {
      if (nextIndex >= _feed.length) {
        unawaited(_loadMore());
      }
      return;
    }
    final Drama next = _feed[nextIndex];
    if (_next?.dramaId == next.id ||
        _current?.dramaId == next.id ||
        _failed.contains(next.id)) {
      return;
    }
    final int token = _loadToken;
    _preloadingToken = token;
    try {
      await _loadPreload(next, token);
    } finally {
      if (_preloadingToken == token) _preloadingToken = null;
    }
  }

  Future<void> _loadPreload(Drama next, int token) async {
    final _FeedMedia? media = await _prepareMedia(
      next,
      role: PlayerRole.preload,
    );
    if (!mounted || token != _loadToken || !widget.active) {
      await media?.dispose();
      return;
    }
    if (media == null) {
      _failed.add(next.id);
      return;
    }
    _next = media;
    if (mounted) {
      setState(() {});
    }
    final bool ok = await _openMedia(media);
    if (!mounted || token != _loadToken || !widget.active) {
      await _retire(media);
      return;
    }
    if (!ok) {
      _next = null;
      _failed.add(next.id);
      await _retire(media);
      if (mounted) {
        setState(() {});
      }
      return;
    }
    media.ready = true;
    if (mounted) {
      setState(() {});
    }
  }

  /// 自动翻页：游标来自上一页，追加去重后的新推荐。
  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore || _cursor.isEmpty) {
      return;
    }
    _loadingMore = true;
    try {
      final HomeFeed next = await ref.read(
        homeFeedProvider(HomeFeedKey('推荐', _cursor)).future,
      );
      if (!mounted) {
        return;
      }
      final Set<String> known = _feed.map((Drama d) => d.id).toSet();
      final List<Drama> more = next.items
          .where((Drama d) => !known.contains(d.id))
          .toList(growable: false);
      if (more.isEmpty && next.cursor == _cursor) {
        _hasMore = false;
        return;
      }
      setState(() {
        _feed = <Drama>[..._feed, ...more];
        _cursor = next.cursor;
        _hasMore = next.hasMore;
      });
    } catch (_) {
      // 下一页失败不影响已加载内容，继续滑动可再次触发。
    } finally {
      _loadingMore = false;
    }
  }

  Future<_FeedMedia?> _prepareMedia(
    Drama drama, {
    PlayerRole role = PlayerRole.main,
  }) async {
    Player? player;
    PlayerProbe? probe;
    try {
      final repo = ref.read(playbackRepositoryProvider);
      final List<EpisodeInfo> episodes = await repo.episodes(drama.id);
      if (episodes.isEmpty) {
        _logFeedFailure(PlayerOpenFailure.noStream);
        return null;
      }
      final EpisodeInfo first = episodes.firstWhere(
        (EpisodeInfo item) => item.playable,
        orElse: () => episodes.first,
      );
      // 随心看是前台播放：走带恢复的解析，坏流还有机会换到可解码的编码。
      final PlaybackBundle bundle = await repo.resolveForPlayback(first.id);
      final StreamInfo? stream = bundle.decodablePreferred ??
          bundle.preferred ??
          (bundle.streams.isEmpty ? null : bundle.streams.first);
      if (stream == null || stream.url.isEmpty) {
        _logFeedFailure(PlayerOpenFailure.noStream);
        return null;
      }
      final PlayerBundle created = widget.environment.createPlayer(
        videoOutputConfiguration(defaultVideoOutputMode()),
        entry: PlayerEntry.watchFeed,
        role: role,
      );
      player = created.player;
      probe = created.probe;
      return _FeedMedia(
        dramaId: drama.id,
        player: created.player,
        controller: created.controller,
        bundle: bundle,
        stream: stream,
        episodeCount: episodes.length,
        probe: created.probe,
      );
    } catch (_) {
      _logFeedFailure(PlayerOpenFailure.exception);
      probe?.release();
      try {
        await player?.dispose();
      } catch (_) {}
      return null;
    }
  }

  /// 看剧流开流失败的固定类别；原始错误文本不进入日志。
  void _logFeedFailure(PlayerOpenFailure failure) {
    widget.environment.diagnosticSink?.record(
      'feed_open_failure',
      <String, Object>{'failure': failure},
    );
  }

  bool _isAttached(_FeedMedia media) =>
      mounted && (identical(_current, media) || identical(_next, media));

  Future<bool> _openMedia(_FeedMedia media) async {
    try {
      // 页面已先挂上 Video/Surface，再 open。
      await WidgetsBinding.instance.endOfFrame;
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (!_isAttached(media)) return false;
      if (media.bundle.hasKey) {
        await (media.player.platform as dynamic).setProperty(
          'demuxer-lavf-o',
          'decryption_key=${media.bundle.contentKeyHex}',
        );
      }
      await (media.player.platform as dynamic).setProperty(
        'user-agent',
        kCdnUserAgent,
      );
      await media.player.setVolume(0);
      if (!_isAttached(media)) return false;
      await media.player.open(Media(media.stream.url), play: false);
      bool rendered = true;
      await media.controller?.waitUntilFirstFrameRendered.timeout(
        const Duration(seconds: 6),
        onTimeout: () {
          rendered = false;
        },
      );
      if (!rendered) {
        media.probe?.note('player_open_failure', <String, Object>{
          'failure': PlayerOpenFailure.firstFrame,
        });
        return false;
      }
      media.probe?.note('player_opened', <String, Object>{
        'autoplay': identical(_current, media) && _canPlay,
        'encrypted': media.bundle.hasKey,
      });
      return true;
    } catch (_) {
      media.probe?.note('player_open_failure', <String, Object>{
        'failure': PlayerOpenFailure.exception,
      });
      return false;
    }
  }

  void _onPageChanged(int index) {
    setState(() => _index = index);
    if (index >= 0 && index < _feed.length) {
      // 记住停在哪一部，下次进这条流从它的下一部接着往下刷。
      unawaited(saveFeedLastSeriesId(_feed[index].id));
    }
    if (!widget.active) {
      return;
    }
    // 接近列表尾部时自动取下一页推荐，形成无限刷。
    if (index >= _feed.length - 2) {
      unawaited(_loadMore());
    }
    final Drama drama = _feed[index];
    final _FeedMedia? promoted = _next;
    if (promoted != null &&
        promoted.dramaId == drama.id &&
        promoted.ready) {
      final _FeedMedia? old = _current;
      _current = promoted;
      _next = null;
      _loadToken++;
      _loading = false;
      promoted.probe?.setRole(PlayerRole.main);
      if (mounted) {
        setState(() {});
      }
      unawaited(_retire(old));
      unawaited(_playCurrent(promoted));
      unawaited(_preloadNext());
      return;
    }
    // 预加载失败过的剧，用户切到这一页时再试一次。
    _failed.remove(drama.id);
    unawaited(_ensureCurrent(drama));
  }

  void _togglePlay(Drama drama) {
    if (!_canPlay || _currentDrama()?.id != drama.id) return;
    final _FeedMedia? media = _current;
    if (media?.ready != true) {
      if (!_loading && _autoplayAllowed) {
        // 手动点画面时允许对失败的剧再试一次。
        _failed.remove(drama.id);
        unawaited(_ensureCurrent(drama));
      }
      return;
    }
    final _FeedMedia ready = media!;
    unawaited(_queueAudio(() async {
      if (!_ownsAudio(ready)) return;
      if (ready.player.state.playing) {
        await ready.player.pause();
      } else {
        await ready.player.setVolume(_muted ? 0 : 100);
        if (_ownsAudio(ready)) await ready.player.play();
      }
    }));
  }

  Future<void> _openFull(Drama drama) async {
    if (!_canPlay || _currentDrama()?.id != drama.id) {
      return;
    }
    // 真实 feed 的 Drama.episodes 常为 0；用已解析到的分集数补齐，
    // 否则 openPlayer 会把它当成未开播直接拦截。
    final int count = _current?.episodeCount ?? drama.episodes;
    final Drama target = count > 0 && count != drama.episodes
        ? _withEpisodeCount(drama, count)
        : drama;
    // 播放页盖住本页期间信息流一律不出声：预览可能还在解析 / 开流，
    // 只在点按当下 pause 一次挡不住随后完成的自动播放。
    _playerOpen = true;
    await _pause(_current);
    if (!mounted || !widget.active) {
      _playerOpen = false;
      return;
    }
    final bool closedBySleepTimer = await openPlayer(
      context,
      target,
      assumePlayable: true,
      environment: widget.environment,
    );
    _playerOpen = false;
    // 定时关闭退出的不恢复信息流：否则「已停止播放」的提示下面还在出声。
    if (closedBySleepTimer || !mounted || !widget.active) {
      return;
    }
    // 复用正常的恢复路径：已就绪就直接出声并补预加载；预览是在播放页
    // 打开期间才开完流的（或被回收了），也由它重新拉起。
    final Drama? current = _currentDrama();
    if (current == null) {
      return;
    }
    _failed.remove(current.id);
    unawaited(_ensureCurrent(current));
  }

  Drama _withEpisodeCount(Drama drama, int count) {
    return Drama(
      id: drama.id,
      title: drama.title,
      kind: drama.kind,
      category: drama.category,
      tags: drama.tags,
      episodes: count,
      rating: drama.rating,
      viewers: drama.viewers,
      description: drama.description,
      coverColors: drama.coverColors,
      coverUrl: drama.coverUrl,
      episodeTitles: drama.episodeTitles,
      badge: drama.badge,
    );
  }

  void _toggleMute() {
    setState(() => _muted = !_muted);
    final _FeedMedia? media = _current;
    if (media == null) return;
    unawaited(_queueAudio(() async {
      if (_ownsAudio(media)) await media.player.setVolume(_muted ? 0 : 100);
    }));
  }

  void _shuffle() {
    _loadToken++;
    _loading = false;
    final _FeedMedia? oldCurrent = _current;
    final _FeedMedia? oldNext = _next;
    _current = null;
    _next = null;
    _failed.clear();
    _initialized = false;
    _feed = mockDramas;
    _cursor = '';
    _hasMore = false;
    _loadingMore = false;
    _prefetchedExtraPage = false;
    unawaited(_retire(oldCurrent));
    unawaited(_retire(oldNext));
    _index = 0;
    ref.invalidate(homeFeedProvider(_feedKey));
    if (_controller.hasClients) {
      _controller.jumpToPage(0);
    }
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AsyncValue<HomeFeed>>(homeFeedProvider(_feedKey), (
      AsyncValue<HomeFeed>? previous,
      AsyncValue<HomeFeed> next,
    ) {
      final List<Drama>? before = previous?.value?.items;
      final List<Drama>? after = next.value?.items;
      if (before != after) {
        _loadToken++;
        _loading = false;
        final _FeedMedia? oldCurrent = _current;
        final _FeedMedia? oldNext = _next;
        _current = null;
        _next = null;
        _failed.clear();
        _initialized = false;
        _feed = mockDramas;
        _cursor = '';
        _hasMore = false;
        _loadingMore = false;
        _prefetchedExtraPage = false;
        unawaited(_retire(oldCurrent));
        unawaited(_retire(oldNext));
      }
    });

    final AsyncValue<HomeFeed> feedAsync = ref.watch(
      homeFeedProvider(_feedKey),
    );
    final HomeFeed? first = feedAsync.value;
    if (!_initialized && first != null) {
      _initialized = true;
      _feed = first.items.isEmpty ? mockDramas : _rotateFeed(first.items);
      _cursor = first.items.isEmpty ? '' : first.cursor;
      _hasMore = first.items.isEmpty ? false : first.hasMore;
    }
    // 降级 mock 数据的 id 对真实 SDK 无效，只展示封面，不自动解析。
    _autoplayAllowed = first != null && !first.isFallback;
    final int total = _feed.length;
    if (total == 0) {
      return const ColoredBox(
        color: AppTokens.playerBackground,
        child: Center(
          child: Text('暂无推荐', style: TextStyle(color: Colors.white70)),
        ),
      );
    }
    _scheduleEnsureCurrent();

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor: AppTokens.playerBackground,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
      child: ColoredBox(
        color: AppTokens.playerBackground,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            // 桌面端由 [_handlePointerSignal] 接管滚轮：整页切换，
            // 所以这里关掉连续滚动，避免滚轮既滚一段又切一页。
            Listener(
              onPointerSignal: _handlePointerSignal,
              child: PageView.builder(
                controller: _controller,
                scrollDirection: Axis.vertical,
                physics:
                    _isDesktop ? const NeverScrollableScrollPhysics() : null,
                itemCount: total,
                onPageChanged: _onPageChanged,
                itemBuilder: (BuildContext context, int page) {
                  final Drama drama = _feed[page];
                  // 只有当前剧在这一页挂 Video；下一部在屏幕外预热，
                  // 避免 PageView 未构建相邻页时首帧等待超时。
                  final _FeedMedia? media = _current?.dramaId == drama.id
                      ? _current
                      : (_next?.dramaId == drama.id ? _next : null);
                  return WatchFeedPage(
                    drama: drama,
                    episodeCount: media?.episodeCount ?? drama.episodes,
                    player: media?.player,
                    controller: media?.controller,
                    ready: media?.ready ?? false,
                    isLast: page == total - 1,
                    onTogglePlay: () => _togglePlay(drama),
                    onOpenFull: () => _openFull(drama),
                  );
                },
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                bottom: false,
                child: SizedBox(
                  height: 44,
                  child: Stack(
                    children: <Widget>[
                      const Center(
                        child: Text(
                          '推荐',
                          style: TextStyle(
                            fontSize: 18,
                            height: 1.2,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                          ),
                        ),
                      ),
                      Positioned(
                        right: 4,
                        top: 0,
                        bottom: 0,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            IconButton(
                              tooltip: _muted ? '取消静音' : '静音',
                              onPressed: _toggleMute,
                              icon: Icon(
                                _muted
                                    ? Icons.volume_off_rounded
                                    : Icons.volume_up_rounded,
                                size: 21,
                                color: Colors.white,
                              ),
                            ),
                            IconButton(
                              tooltip: '换一批',
                              onPressed: _shuffle,
                              icon: const Icon(
                                Icons.refresh_rounded,
                                size: 22,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
