import 'dart:async';
import 'dart:io';

import 'package:openhongguo/openhongguo.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/diagnostic_log.dart';
import '../../services/runtime_config.dart';

/// 水果端 SDK 客户端单例。
///
/// 首次访问时创建匿名设备（默认机型小米 14），设备档案由 SDK 持久化，
/// 后续请求复用同一台设备。所有仓库共享这一个实例。
class OpenhongguoService {
  OpenhongguoService._();

  static final OpenhongguoService instance = OpenhongguoService._();

  /// 记住被 [DeviceRotation] 接管的那份设备档案，下次启动继续用它。
  static const String _profilePreference = 'sdk.playbackDeviceDirectory.v1';
  static const String _profilePrefix = 'apex-playback-device-';
  static final RegExp _profileName = RegExp('^$_profilePrefix[a-zA-Z0-9_-]+\$');

  OpenhongguoClient? _client;

  /// 签名服务不可用时的一次性降级标记：本次会话改用 SDK 内置签名。
  /// 只降级不回弹，避免每轮请求都去撞挂掉的服务；设置页刷新配置后可以恢复。
  static bool _signerFallback = false;

  /// 是否已降级到内置签名（设置页展示用）。
  static bool get signerFallbackActive => _signerFallback;

  /// 标记降级并重建客户端；幂等，失败也不抛。
  static void activateSignerFallback() {
    if (_signerFallback) {
      return;
    }
    _signerFallback = true;
    // 幂等保证只记一次：签名服务不可用是排查播放链路的关键事件。
    DiagnosticLog.instance.record('signer_fallback');
    unawaited(resetClient());
  }

  /// 恢复使用签名服务（设置页刷新配置后调用）。
  static void clearSignerFallback() {
    _signerFallback = false;
  }

  /// 上一次 create/release 的守卫，避免并发首触发生成多个客户端。
  Future<OpenhongguoClient>? _creating;

  /// 拿到可用的客户端；首次调用会注册匿名设备。
  Future<OpenhongguoClient> client() {
    final OpenhongguoClient? existing = _client;
    if (existing != null) {
      return Future<OpenhongguoClient>.value(existing);
    }
    return _creating ??= _createClient().whenComplete(() => _creating = null);
  }

  /// 绑定本单例的设备轮换器：换成功后直接接管当前客户端。
  static DeviceRotation rotation() => DeviceRotation(
        currentClient: () => instance.client(),
        adopt: (OpenhongguoClient client) => instance._client = client,
      );

  /// 建档位置跟随 SDK 默认档案所在目录（Android 上是不参与备份的 no_backup）。
  static Future<Directory> deviceRoot() async {
    final Directory support = Platform.isWindows
        ? await getApplicationCacheDirectory()
        : await getApplicationSupportDirectory();
    final String base = Platform.isAndroid
        ? '${support.parent.path}${Platform.pathSeparator}no_backup'
        : support.path;
    return Directory('$base${Platform.pathSeparator}openhongguo');
  }

  static File profileFile(Directory directory) => File(
        '${directory.path}${Platform.pathSeparator}anonymous.json',
      );

  Future<OpenhongguoClient> _createClient() async {
    final Directory? selected = await _rememberedProfile();
    // 0.2.1 起播放请求带真实 argus/ladon 签名，设备不再被整批判空，
    // 换设备次数回到 SDK 默认的 2 次，只作为偶发坏设备的兜底。
    // 等配置就绪再建客户端：客户端一旦建好就不会再读配置，这里等错了
    // 会导致整个会话都走内置签名（新装用户首次启动最容易踩）。
    await RuntimeConfig.ready();
    // 签名服务由 runtime.json 远程配置（signer.url）：配置了就交给它签，
    // 没配置就沿用 SDK 内置签名。
    final String signer =
        _signerFallback ? '' : RuntimeConfig.signerUrl.value.trim();
    final String token = RuntimeConfig.signerToken.value.trim();
    final String scope = RuntimeConfig.signerScope.value.trim();
    final OpenhongguoClient client = await OpenhongguoClient.create(
      ClientOptions(
        deviceResets: 2,
        profilePath: selected == null ? null : profileFile(selected).path,
        signerUrl: signer.isEmpty ? null : signer,
        signerToken: token.isEmpty ? null : token,
        signerScope: scope.isEmpty ? null : scope,
      ),
    );
    _client = client;
    return client;
  }

  /// 释放当前客户端，下次用到时按最新配置重建（设置页刷新配置后调用）。
  static Future<void> resetClient() async {
    final OpenhongguoClient? previous = instance._client;
    instance._client = null;
    if (previous != null) {
      await previous.release();
    }
  }

  /// 读取上次被轮换接管的那份档案；文件已经不在时退回 SDK 默认档案。
  Future<Directory?> _rememberedProfile() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? name = prefs.getString(_profilePreference);
      if (name == null || !_profileName.hasMatch(name)) {
        return null;
      }
      final Directory root = await deviceRoot();
      final Directory directory =
          Directory('${root.path}${Platform.pathSeparator}$name');
      return await profileFile(directory).exists() ? directory : null;
    } catch (_) {
      // 本地设置不可读不影响使用默认档案。
      return null;
    }
  }

  /// 丢弃当前匿名设备，下次请求时重新注册。
  Future<void> resetDevice() async {
    final OpenhongguoClient? client = _client;
    if (client == null) {
      return;
    }
    await client.resetDevice();
  }

  /// 释放原生客户端；之后的调用都会失败。
  Future<void> release() async {
    final OpenhongguoClient? client = _client;
    _client = null;
    await client?.release();
  }

  /// 把 SDK 异常翻译成带语义的 App 异常。
  static ApiException translate(Object error) {
    if (error is OpenhongguoException) {
      // 签名服务挂了不该让用户完全播不了：本次会话退回内置签名。
      if (error.code == ErrorCode.signerUnavailable) {
        activateSignerFallback();
      }
      return ApiException(
        code: error.code.wire,
        message: error.message,
        // 签名不可用通常是瞬时网络抖动，resolve 层会退避重试（见
        // SdkPlaybackRepository._retryableResolve），诊断日志如实标注。
        retryable: error.code == ErrorCode.signerUnavailable
            ? true
            : error.retryable,
        retryAfterMs: error.retryAfterMs,
      );
    }
    return ApiException(
      code: 'UNKNOWN',
      message: error.toString(),
      retryable: false,
    );
  }
}

/// 匿名设备轮换：用一份临时档案注册一台新设备，验证通过才接管为当前设备。
///
/// 用途：同一台设备反复解析出无法解码的流（典型是全部清晰度都是 bytevc2）时，
/// 换一台设备往往能拿到服务端分配的另一档编码。注册次数有限，所以只在
/// 验证确有收益时接管，并带冷却与并发守卫。
class DeviceRotation {
  DeviceRotation({
    required this.currentClient,
    required this.adopt,
    DateTime Function()? now,
    Future<OpenhongguoClient> Function(ClientOptions options)? create,
    Future<Directory> Function()? rootDirectory,
    Future<void> Function(String name)? remember,
  })  : _now = now ?? DateTime.now,
        _create = create ?? OpenhongguoClient.create,
        _rootDirectory = rootDirectory ?? OpenhongguoService.deviceRoot,
        _rememberName = remember ?? _rememberBuiltin;

  /// 同一时间窗口内不再尝试换设备：每次轮换都要注册一台新匿名设备。
  static const Duration cooldown = Duration(minutes: 1);

  /// 取当前生效的客户端。
  final Future<OpenhongguoClient> Function() currentClient;

  /// 接管一台已经验证过的新客户端。
  final void Function(OpenhongguoClient client) adopt;

  final DateTime Function() _now;
  final Future<OpenhongguoClient> Function(ClientOptions options) _create;
  final Future<Directory> Function() _rootDirectory;
  final Future<void> Function(String name) _rememberName;

  /// 进行中的一轮轮换：并发的其他请求复用同一轮，避免同时注册多台设备。
  Future<bool>? _running;
  DateTime? _lastAttempt;

  /// 本实例创建并接管的档案目录，下次轮换时删掉它。
  Directory? _owned;

  /// 换一台新设备执行 [verify]，返回它的结果。
  ///
  /// 返回 null 表示这次没有换（冷却中、正在换、或验证没通过）；调用方应
  /// 按原有结果继续，而不是把它当成错误。
  Future<T?> rotate<T>(
    Future<T?> Function(OpenhongguoClient client) verify,
  ) async {
    final Future<bool>? running = _running;
    if (running != null) {
      if (!await running) {
        return null;
      }
      // 已经换成功：直接在新设备上验证，不再注册第二台。
      try {
        return await verify(await currentClient());
      } catch (_) {
        return null;
      }
    }
    final DateTime? last = _lastAttempt;
    if (last != null && _now().difference(last) < cooldown) {
      return null;
    }
    final Future<T?> attempt = _verifyAndAdopt(verify);
    _running = attempt.then(
      (T? value) => value != null,
      onError: (Object _) => false,
    );
    try {
      return await attempt;
    } finally {
      _running = null;
      _lastAttempt = _now();
    }
  }

  Future<T?> _verifyAndAdopt<T>(
    Future<T?> Function(OpenhongguoClient client) verify,
  ) async {
    OpenhongguoClient? candidate;
    Directory? directory;
    bool adopted = false;
    try {
      await currentClient();
      final Directory root = await _rootDirectory();
      await root.create(recursive: true);
      directory = await root.createTemp(OpenhongguoService._profilePrefix);
      final String profilePath =
          OpenhongguoService.profileFile(directory).path;
      // 验证阶段关掉 SDK 自己的换设备：这次只考察这一台新设备。
      candidate = await _create(
        ClientOptions(profilePath: profilePath, deviceResets: 0),
      );
      final T? result = await verify(candidate);
      if (result == null) {
        return null;
      }
      // 验证通过才接管：按常规配置重建，恢复 SDK 自己的网络重试设置。
      await candidate.release();
      candidate = await _create(ClientOptions(profilePath: profilePath));
      adopt(candidate);
      adopted = true;
      await _dropOwned();
      _owned = directory;
      await _rememberName(directory.path.split(Platform.pathSeparator).last);
      return result;
    } catch (_) {
      // 轮换只是「多一次机会」，任何失败都退回调用方已有的结果。
      return null;
    } finally {
      if (!adopted) {
        await _retire(candidate);
        if (directory != null) {
          await _delete(directory);
        }
      }
    }
  }

  /// 上一份由本实例接管的档案已经不用了：删掉，免得磁盘上越积越多。
  Future<void> _dropOwned() async {
    final Directory? previous = _owned;
    _owned = null;
    if (previous != null) {
      await _delete(previous);
    }
  }

  Future<void> _retire(OpenhongguoClient? client) async {
    try {
      await client?.release();
    } catch (_) {
      // 旧客户端释放失败不影响新设备。
    }
  }

  Future<void> _delete(Directory directory) async {
    try {
      await directory.delete(recursive: true);
    } catch (_) {
      // 目录删不掉留在磁盘上也无害。
    }
  }

  /// 记住这份档案，下次启动直接用它，否则每次启动都会退回旧设备。
  static Future<void> _rememberBuiltin(String name) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(OpenhongguoService._profilePreference, name);
    } catch (_) {
      // 记不住只影响下次启动，不影响这次已接管的结果。
    }
  }
}

/// 统一的业务异常：携带 SDK 错误码、是否可重试与建议等待时长。
class ApiException implements Exception {
  const ApiException({
    required this.code,
    required this.message,
    required this.retryable,
    this.retryAfterMs,
  });

  final String code;
  final String message;
  final bool retryable;
  final int? retryAfterMs;

  /// 面向用户的提示文案。
  String get userMessage {
    switch (code) {
      case 'RATE_LIMITED':
        return '请求太频繁了，稍等一下再试';
      case 'ANONYMOUS_LIMITED':
        // 服务端匿名接口返回空结果：多数是它自己抖动（实测同时出现过 502、
        // 注册接口 transport 失败），不是设备次数用尽，所以文案保持中性。
        return '内容暂时获取失败，请稍后重试';
      case 'DEVICE_REJECTED':
        return '内容暂时获取失败，请稍后重试';
      case 'AUTHENTICATION_REQUIRED':
      case 'CHALLENGE_REQUIRED':
        return '该内容暂不支持匿名访问';
      case 'CONTENT_UNAVAILABLE':
        return '内容已下架或暂不可用';
      case 'TRANSPORT':
        return '网络异常，请检查网络后重试';
      default:
        return '加载失败，请重试';
    }
  }

  @override
  String toString() => 'ApiException($code): $message';
}
