import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_state/project_info.dart';
import 'diagnostic_log.dart';

/// 播放取址通道。
///
/// 服务端对播放取址的放行会随时段在通道之间切换，某条能用、另一条全空的情况
/// 反复出现过。所以通道不写死在代码里，而是由仓库里的 `runtime.json` 远程指定，
/// 切通道不用重新发版。
enum PlaybackChannel {
  /// 回退链：V5 → video_tab → 旧播放接口。
  auto(''),

  /// 只用 V5 手机端接口。
  v5('v5'),

  /// 只用 video_tab 通道。
  videoTab('video_tab'),

  /// 只用旧播放接口。
  legacy('legacy');

  const PlaybackChannel(this.wire);

  /// 传给 SDK `resolvePlayback(channel:)` 的取值。
  final String wire;

  /// 把配置里的字符串解析成通道；不认识的取值按 [auto] 处理，
  /// 配置写错时宁可回退，也不要一集都播不了。
  static PlaybackChannel parse(Object? raw) {
    if (raw is! String) {
      return PlaybackChannel.auto;
    }
    switch (raw.trim().toLowerCase()) {
      case 'v5':
        return PlaybackChannel.v5;
      case 'video_tab':
      case 'videotab':
      case 'tab':
        return PlaybackChannel.videoTab;
      case 'legacy':
      case 'video_model':
        return PlaybackChannel.legacy;
      default:
        return PlaybackChannel.auto;
    }
  }
}

/// 远程运行时配置（`runtime.json`）。
///
/// 只放"改一行就能让线上行为变一下"的开关，目前只有播放取址通道。
/// 取配置失败或过期时沿用上一次缓存，没有缓存就是默认回退链——任何情况下
/// 都不能因为配置拿不到而影响启动。
///
/// ```json
/// {"playback": {"channel": "video_tab"}}
/// ```
class RuntimeConfig {
  const RuntimeConfig._();

  /// 配置候选地址，与 `updates.json` 同一套镜像链：xget 直连最快，
  /// jsDelivr 双节点兜底，最后才是 GitHub raw 官方地址。
  static List<String> urls({required String owner, required String repo}) {
    return <String>[
      'https://xget.xi-xu.me/gh/$owner/$repo/raw/master/runtime.json',
      'https://cdn.jsdelivr.net/gh/$owner/$repo@master/runtime.json',
      'https://fastly.jsdelivr.net/gh/$owner/$repo@master/runtime.json',
      'https://raw.githubusercontent.com/$owner/$repo/master/runtime.json',
    ];
  }

  /// 当前生效的取址通道。UI 与仓库层直接读这个 notifier。
  static final ValueNotifier<PlaybackChannel> playbackChannel =
      ValueNotifier<PlaybackChannel>(PlaybackChannel.auto);

  /// 内置的默认签名服务：网络配置一次都没拉到（新装 + 镜像不可达）时也能用。
  /// 它和 runtime.json 里的值一样是公开信息，内置只为兜底，不增加暴露面。
  static const String defaultSignerUrl = 'https://sign.sxuan.top';
  static const String defaultSignerToken = 'f7b63fb1844479983bb1c01c46919de2d11ddc9a979f0b4a720964fa05a048d3';

  /// openhongguo-signer 签名服务的地址；为空时用 SDK 内置签名。
  ///
  /// 2026-12-02 抓包验证：服务端只认签名服务（真 libmetasec）产出的 x-medusa，
  /// 内置签名那档会被判空。跑一个签名服务、把地址填进 runtime.json 即可恢复。
  static final ValueNotifier<String> signerUrl =
      ValueNotifier<String>(defaultSignerUrl);

  /// 签名服务的 token；服务端没开 SIGNER_TOKEN 时留空。
  static final ValueNotifier<String> signerToken =
      ValueNotifier<String>(defaultSignerToken);

  /// 哪些请求交给签名服务：`playback`（默认，只签播放取址）或 `all`。
  /// 目录、详情、弹幕用内置签名就够，服务端只卡播放；只签播放能把签名
  /// 请求量压到约三成。
  static final ValueNotifier<String> signerScope =
      ValueNotifier<String>(defaultSignerScope);

  static const String defaultSignerScope = 'playback';

  static const String _channelKey = 'runtime.playbackChannel.v2';
  static const String _fetchedAtKey = 'runtime.playbackChannel.fetchedAt.v2';
  static const String _signerUrlKey = 'runtime.signerUrl.v2';
  static const String _signerTokenKey = 'runtime.signerToken.v2';
  static const String _signerScopeKey = 'runtime.signerScope.v2';
  static const Duration _ttl = Duration(hours: 6);

  /// 测试用：覆盖取配置的实现，避免单测触发真实网络。
  @visibleForTesting
  static Future<String?> Function(Uri uri)? fetchOverride;
  static const Duration _timeout = Duration(seconds: 8);

  /// 拉一次配置并应用。
  ///
  /// 先应用缓存（离线也有值），缓存未过期且不是强制刷新就直接返回；
  /// 否则按 [urls] 顺序尝试，第一个解析成功的地址生效。
  /// [fetch] 与 [now] 只为测试注入。
  /// 只把磁盘缓存里的配置应用上，不发任何请求。启动时在 runApp 之前等待它，
  /// 保证 SDK 客户端创建时已经拿到签名服务地址（否则整个会话都走内置签名）。
  static Future<void> applyCached() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? cached = prefs.getString(_channelKey);
    if (cached != null) {
      _apply(PlaybackChannel.parse(cached));
    }
    final String? url = prefs.getString(_signerUrlKey);
    if (url != null) {
      signerUrl.value = url;
    }
    final String? token = prefs.getString(_signerTokenKey);
    if (token != null) {
      signerToken.value = token;
    }
    final String? scope = prefs.getString(_signerScopeKey);
    if (scope != null && scope.trim().isNotEmpty) {
      signerScope.value = scope.trim();
    }
    _cacheApplied = true;
  }

  static bool _cacheApplied = false;

  /// SDK 客户端创建前等待配置就绪：已有缓存直接返回；没有缓存时最多等
  /// [timeout] 去拉一次配置（新装用户的首次启动走这条，避免整场用内置签名）。
  static Future<void> ready({
    Duration timeout = const Duration(seconds: 4),
    Future<String?> Function(Uri uri)? fetch,
  }) async {
    if (!_cacheApplied) {
      await applyCached();
    }
    if (signerUrl.value.isNotEmpty) {
      return;
    }
    try {
      await load(fetch: fetch).timeout(timeout);
    } catch (_) {
      // 超时或失败都不阻塞启动：没有签名服务时按内置签名走。
    }
  }

  /// 清掉缓存并立刻重新拉取；用于设置页的「刷新运行时配置」。
  static Future<void> refreshNow({
    Future<String?> Function(Uri uri)? fetch,
    DateTime Function()? now,
  }) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.remove(_channelKey);
    await prefs.remove(_fetchedAtKey);
    await prefs.remove(_signerUrlKey);
    await prefs.remove(_signerTokenKey);
    await prefs.remove(_signerScopeKey);
    signerUrl.value = defaultSignerUrl;
    signerToken.value = defaultSignerToken;
    signerScope.value = defaultSignerScope;
    playbackChannel.value = PlaybackChannel.auto;
    await load(force: true, fetch: fetch, now: now);
  }

  static Future<void> load({
    bool force = false,
    Future<String?> Function(Uri uri)? fetch,
    DateTime Function()? now,
  }) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final DateTime current = (now ?? DateTime.now)();
    if (!_cacheApplied) {
      await applyCached();
    }
    final String? cached = prefs.getString(_channelKey);
    final int fetchedAt = prefs.getInt(_fetchedAtKey) ?? 0;
    final bool fresh = current.millisecondsSinceEpoch - fetchedAt <
        _ttl.inMilliseconds;
    if (!force && cached != null && fresh) {
      return;
    }
    final Future<String?> Function(Uri uri) request =
        fetch ?? fetchOverride ?? _httpGet;
    for (final String url in urls(
      owner: projectRepoOwner,
      repo: projectRepoName,
    )) {
      try {
        final String? body = await request(Uri.parse(url));
        final String? raw = _channelValue(body);
        final String? signer = _signerField(body, 'url');
        final String scopeValue = (_signerField(body, 'scope') ?? '').trim();
        if (raw == null && signer == null && scopeValue.isEmpty) {
          continue;
        }
        if (raw != null) {
          _apply(PlaybackChannel.parse(raw));
          await prefs.setString(_channelKey, raw);
        }
        if (signer != null) {
          signerUrl.value = signer.trim();
          await prefs.setString(_signerUrlKey, signerUrl.value);
          final String token = (_signerField(body, 'token') ?? '').trim();
          signerToken.value = token;
          await prefs.setString(_signerTokenKey, token);
        }
        if (scopeValue.isNotEmpty) {
          signerScope.value = scopeValue;
          await prefs.setString(_signerScopeKey, scopeValue);
        }
        await prefs.setInt(_fetchedAtKey, current.millisecondsSinceEpoch);
        // 配置取到与否是排查远程开关是否生效的关键信号，进出诊断日志。
        DiagnosticLog.instance.record('runtime_config', {'ok': true});
        return;
      } catch (error) {
        debugPrint('runtime.json 读取失败 $url: $error');
      }
    }
    DiagnosticLog.instance.record('runtime_config', {'ok': false});
  }

  /// 从配置正文里取出 `signer.<field>`；结构不对返回 null。
  static String? _signerField(String? body, String field) {
    if (body == null || body.trim().isEmpty) {
      return null;
    }
    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is! Map) {
        return null;
      }
      final Object? signer = decoded['signer'];
      if (signer is! Map) {
        return null;
      }
      final Object? value = signer[field];
      return value is String ? value : null;
    } catch (_) {
      return null;
    }
  }

  /// 从配置正文里取出 `playback.channel`；结构不对返回 null。
  static String? _channelValue(String? body) {
    if (body == null || body.trim().isEmpty) {
      return null;
    }
    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is! Map) {
        return null;
      }
      final Object? playback = decoded['playback'];
      if (playback is! Map) {
        return null;
      }
      final Object? channel = playback['channel'];
      return channel is String ? channel : null;
    } catch (_) {
      return null;
    }
  }

  static void _apply(PlaybackChannel channel) {
    if (playbackChannel.value != channel) {
      playbackChannel.value = channel;
    }
  }

  static Future<String?> _httpGet(Uri uri) async {
    final HttpClient client = HttpClient()..connectionTimeout = _timeout;
    try {
      final HttpClientRequest request =
          await client.getUrl(uri).timeout(_timeout);
      final HttpClientResponse response =
          await request.close().timeout(_timeout);
      if (response.statusCode != HttpStatus.ok) {
        return null;
      }
      return await response.transform(utf8.decoder).join().timeout(_timeout);
    } finally {
      client.close(force: true);
    }
  }

  /// 测试用：把通道恢复成默认值并清掉内存状态。
  @visibleForTesting
  static void resetForTest() {
    playbackChannel.value = PlaybackChannel.auto;
    signerUrl.value = defaultSignerUrl;
    signerToken.value = defaultSignerToken;
    signerScope.value = defaultSignerScope;
    _cacheApplied = false;
  }
}
