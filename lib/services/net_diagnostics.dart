import 'diagnostic_log.dart';
import 'watch_sync_service.dart';
import 'webdav_client.dart';

import '../data/remote/openhongguo_service.dart';

/// 网络请求的操作类别：进诊断日志时只能用枚举（不能存原始字符串），
/// 这里给出排查时需要区分的最小集合。
enum NetOp {
  /// 首页频道流。
  discover,

  /// 搜索结果页。
  search,

  /// 搜索联想词。
  suggest,

  /// 搜索页热词与猜你想搜。
  searchHome,

  /// 频道落地页（分类精选）。
  category,

  /// 筛选结果。
  filter,

  /// 筛选面板。
  filterPanel,

  /// 剧集详情。
  detail,

  /// 上新日历。
  newReleases,

  /// 分集列表。
  episodes,

  /// 播放取址。
  resolve,

  /// 弹幕。
  danmaku,

  /// WebDAV 同步。
  sync,
}

/// 网络错误的语义类别：值即落盘的枚举名，改名会改变历史日志的读法。
enum NetErrorKind {
  transport,
  anonymousLimited,
  deviceRejected,
  rateLimited,
  authRequired,
  challengeRequired,
  signerUnavailable,
  contentUnavailable,

  /// 服务端应答正常但列表为空（可能与门禁 / 地区策略有关）。
  empty,

  /// WebDAV 请求失败。
  webdav,

  /// 云端同步文档格式无法解析。
  format,
  unknown,
}

/// 把 `ApiException.code`（SDK 的 wire 码）映射成日志枚举。
NetErrorKind netErrorKindFromApiCode(String code) {
  switch (code) {
    case 'TRANSPORT':
      return NetErrorKind.transport;
    case 'ANONYMOUS_LIMITED':
      return NetErrorKind.anonymousLimited;
    case 'DEVICE_REJECTED':
      return NetErrorKind.deviceRejected;
    case 'RATE_LIMITED':
      return NetErrorKind.rateLimited;
    case 'AUTHENTICATION_REQUIRED':
      return NetErrorKind.authRequired;
    case 'CHALLENGE_REQUIRED':
      return NetErrorKind.challengeRequired;
    case 'SIGNER_UNAVAILABLE':
      return NetErrorKind.signerUnavailable;
    case 'CONTENT_UNAVAILABLE':
      return NetErrorKind.contentUnavailable;
    default:
      return NetErrorKind.unknown;
  }
}

/// 记一条网络层失败。字段刻意全部是枚举 / 布尔 / 数字：
/// 诊断日志不收原始错误文本，避免把链接或账号信息带进导出报告。
void recordNetError({required NetOp op, required Object error}) {
  final NetErrorKind kind;
  final bool retryable;
  int? status;
  switch (error) {
    case ApiException api:
      kind = netErrorKindFromApiCode(api.code);
      retryable = api.retryable;
    case WebDavException dav:
      kind = NetErrorKind.webdav;
      retryable = true;
      status = dav.statusCode;
    case WatchSyncFormatException _:
      kind = NetErrorKind.format;
      retryable = false;
    default:
      kind = NetErrorKind.unknown;
      retryable = false;
  }
  DiagnosticLog.instance.record('net_error', {
    'op': op,
    'kind': kind,
    'retryable': retryable,
    'status': ?status,
  });
}

/// 首页 feed 退回演示数据时记一条，kind 说明退回原因的类别。
void recordFeedFallback({required NetErrorKind kind}) {
  DiagnosticLog.instance.record('feed_fallback', {'kind': kind});
}
