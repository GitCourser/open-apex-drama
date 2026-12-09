import 'dart:convert';
import 'dart:io';

import 'package:apexduanju/app_state/update_channel_prefs.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import 'update_manifest.dart';

/// GitHub Release 检查更新。
///
/// Release 仓库（公开）：Sxuan-Coder/open-apex-drama——存放各平台安装包
/// （Android APK / Windows zip 等）与更新说明，代码在私有仓库。
/// 仓库尚无 release 时 API 返回 404，视为无更新。
class UpdateService {
  const UpdateService._();

  static bool get isSupported => defaultTargetPlatform != TargetPlatform.linux;

  static const String _owner = 'Sxuan-Coder';
  static const String _repo = 'open-apex-drama';
  static const String _latestUrl =
      'https://api.github.com/repos/$_owner/$_repo/releases/latest';
  static const String _releasesUrl =
      'https://api.github.com/repos/$_owner/$_repo/releases?per_page=20';

  /// GitHub 匿名 API 限流：每小时每 IP 只有 60 次。启动、手动点击、
  /// 反复重试都会各自消耗一次，共享出口（公司/运营商 NAT/代理）很容易打满，
  /// 满额后一律 403。所以结果缓存 [_cacheWindow] 分钟，窗口内直接用缓存，
  /// 不再发请求。
  static const Duration _cacheWindow = Duration(minutes: 10);

  /// 官方 API 与镜像清单的请求上限：失败要尽快落到兜底路径，不能让
  /// 启动检查长时间挂着。
  static const Duration _apiTimeout = Duration(seconds: 8);
  static const Duration _manifestTimeout = Duration(seconds: 8);
  static const int _maxManifestBytes = 512 * 1024;

  static const String _cCheckedAt = 'update.checkedAt';
  static const String _cVersion = 'update.version';
  static const String _cNotes = 'update.notes';
  static const String _cUrl = 'update.downloadUrl';
  static const String _cPublishedAt = 'update.publishedAt';
  static const String _cIsPrerelease = 'update.isPrerelease';

  /// 缓存键按通道隔离：稳定通道保持原键名（兼容旧数据），预发布通道
  /// 统一加 `.prerelease` 后缀，两通道互不串味。
  static String _cacheKey(String base, UpdateChannel channel) =>
      channel == UpdateChannel.prerelease ? '$base.prerelease' : base;

  /// 全部更新检查缓存键（两通道），是清理逻辑的唯一真相源。
  static const List<String> _cacheBases = <String>[
    _cCheckedAt,
    _cVersion,
    _cNotes,
    _cUrl,
    _cPublishedAt,
    _cIsPrerelease,
  ];

  /// 清除两个通道的更新检查缓存（不含通道偏好本身与镜像测速缓存）。
  /// 切换更新通道时调用，让下一次检查立即按新通道生效，不等 10 分钟窗口。
  static Future<void> clearCache() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      for (final String base in _cacheBases) {
        await prefs.remove(base);
        await prefs.remove('$base.prerelease');
      }
    } catch (_) {
      // 清不掉只是沿用旧缓存，不阻塞切换。
    }
  }

  /// 检查最新版本。
  ///
  /// 返回 [UpdateInfo] 表示有新版本可更新；返回 null 表示已是最新
  /// （含仓库暂无 release）；仓库不可达等网络错误原样抛出 [UpdateException]，
  /// 由调用方决定提示文案。
  ///
  /// [channel] 为预发布通道时改查 `/releases` 列表（含 prerelease 与正式
  /// 版混排，挑纯数字版本号最大者），列表 API 不可达时回落稳定清单路径，
  /// 保证预发布用户在网络受限时也能至少收到稳定版提示。
  ///
  /// [useCache] 为 true 时，[_cacheWindow] 内重复检查直接用上次结果，
  /// 避免把匿名 API 配额浪费在连点上。
  static Future<UpdateInfo?> check(
    String currentVersion, {
    bool useCache = true,
    UpdateChannel channel = UpdateChannel.stable,

    /// 测试注入用；默认官方 latest API（稳定通道）。
    String? apiUrl,

    /// 测试注入用；预发布通道的 `/releases` 列表地址。
    String? releasesUrl,

    /// 测试注入用；默认 [UpdateManifest.urls]。
    List<String>? manifestUrls,
  }) async {
    if (!isSupported) {
      return null;
    }
    if (useCache) {
      final UpdateInfo? cached = await _readCache(currentVersion, channel);
      if (cached != null) {
        return cached;
      }
      final bool? cachedNoUpdate = await _readCacheSaysLatest(
        currentVersion,
        channel,
      );
      if (cachedNoUpdate == true) {
        return null;
      }
    }

    // 稳定通道：官方 latest API 优先，失败改读国内镜像上的 updates.json。
    // 预发布通道：`/releases` 列表优先，失败同样回落清单（清单只承载
    // 已转正的稳定版，不会把预发布版本误推出去）。
    final String primaryUrl = channel == UpdateChannel.prerelease
        ? (releasesUrl ?? _releasesUrl)
        : (apiUrl ?? _latestUrl);
    try {
      final UpdateInfo? info = channel == UpdateChannel.prerelease
          ? await _checkViaReleasesList(currentVersion, primaryUrl, channel)
          : await _checkViaApi(currentVersion, primaryUrl, channel);
      return info;
    } catch (error) {
      // 官方 API / 预发布列表失败：统一回落国内镜像清单。
      // UpdateException 保留原文案（限流等已翻译成人话），其它异常翻成
      // 通用网络文案；两段过去各写一遍回落，改策略时容易漏掉其中一处。
      final (bool reached, UpdateInfo? info) = await _checkViaManifest(
        currentVersion,
        channel: channel,
        manifestUrls: manifestUrls,
      );
      if (reached) {
        return info;
      }
      if (error is UpdateException) {
        rethrow;
      }
      throw const UpdateException('网络异常，请稍后重试');
    }
  }

  /// 官方 GitHub API 检查。404 视为仓库暂无 release，直接返回 null。
  static Future<UpdateInfo?> _checkViaApi(
    String currentVersion,
    String apiUrl,
    UpdateChannel channel,
  ) async {
    final HttpClient client = HttpClient()..connectionTimeout = _apiTimeout;
    try {
      final HttpClientRequest request = await client
          .getUrl(Uri.parse(apiUrl))
          .timeout(_apiTimeout);
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github+json',
      );
      request.headers.set(HttpHeaders.userAgentHeader, 'ApexDrama-App');
      final HttpClientResponse response = await request.close().timeout(
        _apiTimeout,
      );
      // 404：仓库还没有任何 release——正常路径，不算错误。
      if (response.statusCode == HttpStatus.notFound) {
        return null;
      }
      if (response.statusCode == HttpStatus.forbidden) {
        // 限流是 403 的主因：把剩余等待时间翻译成人话，而不是「服务返回 403」。
        throw UpdateException(_rateLimitMessage(response));
      }
      if (response.statusCode != HttpStatus.ok) {
        throw UpdateException('服务返回 ${response.statusCode}');
      }
      final String body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(_apiTimeout);
      final Map<String, dynamic> json =
          jsonDecode(body) as Map<String, dynamic>;

      final String tag = (json['tag_name'] as String?)?.trim() ?? '';
      final String latest = tag.replaceFirst(RegExp('^v'), '');
      final bool newer =
          latest.isNotEmpty &&
          UpdateManifest.isNewerVersion(latest, currentVersion);
      final UpdateInfo info = UpdateInfo(
        version: latest,
        notes: (json['body'] as String?)?.trim() ?? '',
        downloadUrl: _pickApkUrl(json['assets'] as List<dynamic>?),
        publishedAt: DateTime.tryParse(json['published_at'] as String? ?? ''),
      );
      await _writeCache(info, newer: newer, channel: channel);
      return newer ? info : null;
    } finally {
      client.close(force: true);
    }
  }

  /// 预发布通道：查 `/releases` 列表，挑纯数字版本号最大的条目。
  ///
  /// 列表按创建时间倒序、prerelease 与正式版混排（转正不换版本号，正式
  /// 版就是曾发布过的那个预发布），所以按版本号比较而不是按列表顺序或
  /// prerelease 标记挑选；tag 非纯数字（如历史手工 tag）的条目跳过。
  /// 列表 20 条全量扫描，不做「命中当前版本提前终止」——列表按时间序，
  /// 版本不保证单调，提前终止有漏检风险。
  static Future<UpdateInfo?> _checkViaReleasesList(
    String currentVersion,
    String apiUrl,
    UpdateChannel channel,
  ) async {
    final HttpClient client = HttpClient()..connectionTimeout = _apiTimeout;
    try {
      final HttpClientRequest request = await client
          .getUrl(Uri.parse(apiUrl))
          .timeout(_apiTimeout);
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github+json',
      );
      request.headers.set(HttpHeaders.userAgentHeader, 'ApexDrama-App');
      final HttpClientResponse response = await request.close().timeout(
        _apiTimeout,
      );
      if (response.statusCode == HttpStatus.forbidden) {
        throw UpdateException(_rateLimitMessage(response));
      }
      if (response.statusCode != HttpStatus.ok) {
        throw UpdateException('服务返回 ${response.statusCode}');
      }
      final String body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(_apiTimeout);
      final Object? decoded = jsonDecode(body);
      if (decoded is! List) {
        throw const UpdateException('服务返回数据格式异常');
      }

      // 纯数字版本号（tag 去 v 前缀）才参与比较。
      final RegExp versionPattern = RegExp(r'^\d+(?:\.\d+)*$');
      Map<String, dynamic>? best;
      String? bestVersion;
      for (final Object? item in decoded) {
        if (item is! Map) {
          continue;
        }
        final Map<String, dynamic> entry = item.cast<String, dynamic>();
        final String tag =
            (entry['tag_name'] as String?)?.trim() ?? '';
        final String version = tag.replaceFirst(RegExp('^v'), '');
        if (!versionPattern.hasMatch(version)) {
          continue;
        }
        if (bestVersion == null ||
            UpdateManifest.isNewerVersion(version, bestVersion)) {
          best = entry;
          bestVersion = version;
        }
      }
      if (best == null || bestVersion == null) {
        // 列表为空或没有可比较条目：抛错让 check() 走稳定清单兜底，
        // 与「API 不可达时回落清单」保持同一语义。
        throw const UpdateException('列表中没有可比较的版本');
      }
      final bool newer = UpdateManifest.isNewerVersion(
        bestVersion,
        currentVersion,
      );
      String downloadUrl = _pickApkUrl(best['assets'] as List<dynamic>?);
      // 资产没匹配上时 _pickApkUrl 回退 /releases/latest——latest 页
      // 永远不含预发布包，用户会「点进去下载不到」。预发布场景改回
      // 该版本自己的 Release 页。
      if (downloadUrl == _releasePageUrl()) {
        downloadUrl = 'https://github.com/$_owner/$_repo/releases/tag/v$bestVersion';
      }
      final UpdateInfo info = UpdateInfo(
        version: bestVersion,
        notes: (best['body'] as String?)?.trim() ?? '',
        downloadUrl: downloadUrl,
        publishedAt: DateTime.tryParse(
          best['published_at'] as String? ?? '',
        ),
        isPrerelease: best['prerelease'] == true,
      );
      await _writeCache(info, newer: newer, channel: channel);
      return newer ? info : null;
    } finally {
      client.close(force: true);
    }
  }

  /// 国内兜底：从镜像读取 `updates.json`。
  ///
  /// 返回 `(是否读到清单, 可更新信息)`。清单可达但版本不比当前新时，
  /// 第二项为 null——这是正常结果，不应再抛错。
  static Future<(bool, UpdateInfo?)> _checkViaManifest(
    String currentVersion, {
    required UpdateChannel channel,
    List<String>? manifestUrls,
  }) async {
    final Map<String, dynamic>? json = await _fetchManifest(manifestUrls);
    if (json == null) {
      return (false, null);
    }
    final UpdateManifestEntry? entry = UpdateManifest.latest(json);
    if (entry == null) {
      return (true, null);
    }
    final UpdateTarget target = UpdateTarget.current(
      isWindows: Platform.isWindows,
      isMacos: Platform.isMacOS,
    );
    final bool newer = UpdateManifest.isNewerVersion(
      entry.version,
      currentVersion,
    );
    final UpdateInfo info = UpdateInfo(
      version: entry.version,
      notes: entry.notes,
      downloadUrl:
          entry.downloadFor(target: target) ??
          UpdateManifest.assetUrl(
            owner: _owner,
            repo: _repo,
            version: entry.version,
            target: target,
          ),
      publishedAt: entry.publishedAt,
    );
    await _writeCache(info, newer: newer, channel: channel);
    return (true, newer ? info : null);
  }

  /// 按顺序尝试清单镜像：xget 最新鲜且国内通常最快，失败再退到
  /// jsDelivr / raw。
  ///
  /// 不用并发抢答：jsDelivr 的 `@master` 有缓存，先返回的可能是旧清单，
  /// 会漏掉刚发布的版本。
  static Future<Map<String, dynamic>?> _fetchManifest(
    List<String>? injectedUrls,
  ) async {
    final List<String> urls =
        injectedUrls ?? UpdateManifest.urls(owner: _owner, repo: _repo);
    for (final String url in urls) {
      final Map<String, dynamic>? json = await _fetchJson(url);
      if (json != null) {
        return json;
      }
    }
    return null;
  }

  /// 单个清单地址：6s 连接、8s 读超时；非 200 / 非 JSON / 过大都算失败。
  static Future<Map<String, dynamic>?> _fetchJson(String url) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    try {
      final HttpClientRequest request = await client
          .getUrl(Uri.parse(url))
          .timeout(_manifestTimeout);
      request.headers.set(HttpHeaders.userAgentHeader, 'ApexDrama-App');
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final HttpClientResponse response = await request.close().timeout(
        _manifestTimeout,
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>().catchError((Object _) => response);
        return null;
      }
      if (response.contentLength > _maxManifestBytes) {
        await response.drain<void>().catchError((Object _) => response);
        return null;
      }
      final String body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(_manifestTimeout);
      final Object? decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      if (decoded is Map) {
        return decoded.cast<String, dynamic>();
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 403 的提示文案：带上 GitHub 给的配额重置时间（x-ratelimit-reset）。
  static String _rateLimitMessage(HttpClientResponse response) {
    final String? resetHeader = response.headers.value('x-ratelimit-reset');
    final int resetSeconds = int.tryParse(resetHeader ?? '') ?? 0;
    if (resetSeconds <= 0) {
      return 'GitHub 接口请求过于频繁，请稍后再试';
    }
    final int now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final int waitMinutes = ((resetSeconds - now) / 60).ceil();
    if (waitMinutes <= 0) {
      return 'GitHub 接口请求过于频繁，请重试';
    }
    return 'GitHub 接口限流，请 $waitMinutes 分钟后再试';
  }

  /// 读缓存：命中窗口内且确实有更新时返回 [UpdateInfo]。
  static Future<UpdateInfo?> _readCache(
    String currentVersion,
    UpdateChannel channel,
  ) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    if (!_isFresh(prefs, channel)) {
      return null;
    }
    final String version =
        prefs.getString(_cacheKey(_cVersion, channel)) ?? '';
    final String url = prefs.getString(_cacheKey(_cUrl, channel)) ?? '';
    // 「已是最新」缓存只写版本号、不写下载地址。不能把它当成可更新
    // 结果：用户降级后旧版本号仍大于当前版本，会弹出一个没有下载地址
    // 的假更新。
    if (version.isEmpty ||
        url.isEmpty ||
        !UpdateManifest.isNewerVersion(version, currentVersion)) {
      return null;
    }
    return UpdateInfo(
      version: version,
      notes: prefs.getString(_cacheKey(_cNotes, channel)) ?? '',
      downloadUrl: url,
      publishedAt: DateTime.tryParse(
        prefs.getString(_cacheKey(_cPublishedAt, channel)) ?? '',
      ),
      isPrerelease: prefs.getBool(_cacheKey(_cIsPrerelease, channel)) ?? false,
    );
  }

  /// 读缓存：窗口内上次检查判定「已是最新」时返回 true。
  ///
  /// 缓存版本比当前版本新时不能算数：这是更高版本写下的标记（用户
  /// 降级或运行测试包），对当前版本应重新检查。
  static Future<bool?> _readCacheSaysLatest(
    String currentVersion,
    UpdateChannel channel,
  ) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    if (!_isFresh(prefs, channel)) {
      return null;
    }
    final String version =
        prefs.getString(_cacheKey(_cVersion, channel)) ?? '';
    if (version.isEmpty) {
      return null;
    }
    return !UpdateManifest.isNewerVersion(version, currentVersion);
  }

  static bool _isFresh(SharedPreferences prefs, UpdateChannel channel) {
    final int checkedAt =
        prefs.getInt(_cacheKey(_cCheckedAt, channel)) ?? 0;
    if (checkedAt <= 0) {
      return false;
    }
    final int elapsed =
        DateTime.now().millisecondsSinceEpoch - checkedAt;
    return elapsed >= 0 && elapsed < _cacheWindow.inMilliseconds;
  }

  static Future<void> _writeCache(
    UpdateInfo info, {
    required bool newer,
    required UpdateChannel channel,
  }) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String kCheckedAt = _cacheKey(_cCheckedAt, channel);
    final String kVersion = _cacheKey(_cVersion, channel);
    final String kNotes = _cacheKey(_cNotes, channel);
    final String kUrl = _cacheKey(_cUrl, channel);
    final String kPublishedAt = _cacheKey(_cPublishedAt, channel);
    final String kIsPrerelease = _cacheKey(_cIsPrerelease, channel);
    await prefs.setInt(kCheckedAt, DateTime.now().millisecondsSinceEpoch);
    if (!newer) {
      // 已是最新：保留版本号用于判定命中，但不当作可更新结果。
      await prefs.setString(
        kVersion,
        info.version.isEmpty ? '0.0.0' : info.version,
      );
      await prefs.remove(kNotes);
      await prefs.remove(kUrl);
      await prefs.remove(kPublishedAt);
      await prefs.remove(kIsPrerelease);
      return;
    }
    await prefs.setString(kVersion, info.version);
    await prefs.setString(kNotes, info.notes);
    await prefs.setString(kUrl, info.downloadUrl);
    await prefs.setString(
      kPublishedAt,
      info.publishedAt?.toIso8601String() ?? '',
    );
    await prefs.setBool(kIsPrerelease, info.isPrerelease);
  }

  /// 从 release assets 里挑当前平台的下载资产（按 dart:io 平台分支）：
  /// - Windows：`.zip` / `.msix` / `.exe`，名称含 `windows-x64` 优先；
  /// - macOS：`.zip`，名称含 `macos` 优先；
  /// - Android / 其他：`.apk`，arm64-v8a 优先（原有逻辑不变）；
  /// 都没有则回退 release 页面（浏览器里手动选择）。
  static String _pickApkUrl(List<dynamic>? assets) {
    if (assets == null || assets.isEmpty) {
      return _releasePageUrl();
    }
    if (Platform.isWindows) {
      return _pickWindowsAssetUrl(assets);
    }
    if (Platform.isMacOS) {
      return _pickMacosAssetUrl(assets);
    }
    return _pickAndroidApkUrl(assets);
  }

  /// macOS 资产筛选：只认名称含 `macos` 的 zip（发布命名约定
  /// `ApexDrama-<版本>-macos-universal.zip`），找不到就回退 release 页面。
  ///
  /// 这里不能像 Windows 那样退而求其次接受「任意 zip」：仓库同时发布
  /// `ApexDrama-<版本>-windows-x64.zip`，宽松匹配会把 Windows 包给 macOS
  /// 用户，下载下来根本打不开。
  ///
  /// 不进应用内自动安装：替换正在运行的 .app 需要先杀掉自己再起辅助进程，
  /// 分发场景下不划算。拿到地址后由 [UpdatePrompt] 打开网页，用户自己拖进
  /// 「应用程序」。
  static String _pickMacosAssetUrl(List<dynamic> assets) {
    for (final dynamic asset in assets) {
      final Map<String, dynamic> a = asset as Map<String, dynamic>;
      final String name = (a['name'] as String?) ?? '';
      final String url = (a['browser_download_url'] as String?) ?? '';
      if (url.isEmpty || !name.endsWith('.zip')) {
        continue;
      }
      if (name.toLowerCase().contains('macos')) {
        return url;
      }
    }
    return _releasePageUrl();
  }

  /// 仅测试用：暴露 [macOS 资产筛选][_pickMacosAssetUrl]。
  ///
  /// `_pickApkUrl` 按 `Platform.isMacOS` 分支，测试进程跑在宿主机上，
  /// 没法在 Linux CI 里覆盖到 macOS 这一支，所以单独开口。
  @visibleForTesting
  static String pickMacosAssetUrlForTest(List<dynamic> assets) =>
      _pickMacosAssetUrl(assets);

  /// Windows 资产筛选：优先名称含 `windows-x64` 的 zip/msix/exe（发布
  /// 命名约定如 `ApexDrama-1.1.0-windows-x64.zip`），其次任意匹配
  /// 扩展名的资产，都没有则回退 release 页面。
  static String _pickWindowsAssetUrl(List<dynamic> assets) {
    String? any;
    for (final dynamic asset in assets) {
      final Map<String, dynamic> a = asset as Map<String, dynamic>;
      final String name = (a['name'] as String?) ?? '';
      final String url = (a['browser_download_url'] as String?) ?? '';
      if (url.isEmpty || !_isWindowsAssetName(name)) {
        continue;
      }
      if (name.toLowerCase().contains('windows-x64')) {
        return url;
      }
      any ??= url;
    }
    return any ?? _releasePageUrl();
  }

  static bool _isWindowsAssetName(String name) {
    return name.endsWith('.zip') ||
        name.endsWith('.msix') ||
        name.endsWith('.exe');
  }

  /// Android 资产筛选：优先 arm64（主流机型），其次任意 .apk。
  static String _pickAndroidApkUrl(List<dynamic> assets) {
    String? any;
    for (final dynamic asset in assets) {
      final Map<String, dynamic> a = asset as Map<String, dynamic>;
      final String name = (a['name'] as String?) ?? '';
      final String url = (a['browser_download_url'] as String?) ?? '';
      if (!url.isNotEmpty || !name.endsWith('.apk')) {
        continue;
      }
      if (name.contains('arm64-v8a')) {
        return url;
      }
      any ??= url;
    }
    return any ?? _releasePageUrl();
  }

  static String _releasePageUrl() =>
      'https://github.com/$_owner/$_repo/releases/latest';
}

/// 可用的更新信息。
class UpdateInfo {
  const UpdateInfo({
    required this.version,
    required this.notes,
    required this.downloadUrl,
    this.publishedAt,
    this.isPrerelease = false,
  });

  /// 新版本号（tag 去掉 v 前缀），如 1.0.1。
  final String version;

  /// Release 说明正文（Markdown 原文，UI 以纯文本分行展示）。
  final String notes;

  /// 下载地址（浏览器打开）：Android 为 APK，Windows 为 zip/msix/exe
  /// 安装包；没有匹配资产时回退 release 页面。
  final String downloadUrl;
  final DateTime? publishedAt;

  /// 是否为 GitHub prerelease Release（预发布通道才会为 true）。
  final bool isPrerelease;
}

/// 检查失败（网络不可达 / 服务异常）。
class UpdateException implements Exception {
  const UpdateException(this.message);

  final String message;

  @override
  String toString() => message;
}
