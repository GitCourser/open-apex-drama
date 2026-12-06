import '../../models/playback.dart';

/// 一次下载任务选定的流：与投屏同一套「单文件 MP4」判据。
class DownloadMedia {
  const DownloadMedia({
    required this.upstream,
    this.backupUpstream,
    required this.contentKeyHex,
    required this.definition,
  });

  final Uri upstream;
  final Uri? backupUpstream;

  /// CENC 内容密钥（小写十六进制）；明文流为空。
  final String contentKeyHex;

  /// 清晰度标签，落盘 meta.json 用。
  final String definition;

  bool get encrypted => contentKeyHex.isNotEmpty;
}

/// 该流能否下载：与 [castableStream] 同判据——只支持单文件 MP4，
/// HLS / 分段 DASH / 无地址 / 不可解码（bytevc2）一律排除；
/// 加密流还要求拿到密钥且为 CENC。
StreamInfo? downloadableStream(StreamInfo stream, PlaybackBundle bundle) {
  if (stream.url.isEmpty || stream.undecodable || stream.dash || stream.hls) {
    return null;
  }
  if (!stream.protected) {
    return stream;
  }
  final bool cenc =
      stream.encryption.isEmpty || stream.encryption == 'cenc-aes-ctr';
  return cenc && bundle.hasKey ? stream : null;
}

/// 挑选下载用的一路流。下载产物会被解密成明文，所以「明文优先」
/// 对最终画质没有意义：直接同档位 H.264 优先、分辨率最高，
/// 避免把同一画质的加密高清晰度档漏掉。
StreamInfo? pickDownloadStream(PlaybackBundle bundle, {String? preferred}) {
  final List<StreamInfo> candidates = <StreamInfo>[
    for (final StreamInfo s in bundle.streams)
      if (downloadableStream(s, bundle) != null) s,
  ];
  if (candidates.isEmpty) {
    return null;
  }
  if (preferred != null && preferred.isNotEmpty) {
    for (final StreamInfo s in candidates) {
      if (s.definition == preferred) {
        return s;
      }
    }
  }
  candidates.sort((StreamInfo a, StreamInfo b) {
    if (_h264(a) != _h264(b)) {
      return _h264(a) ? -1 : 1;
    }
    return b.height.compareTo(a.height);
  });
  return candidates.first;
}

bool _h264(StreamInfo s) =>
    s.codec == 'h264' || s.codec == 'avc' || s.codec == 'avc1';

/// 由解析结果拼出下载媒体；没有可下载的流返回 null。
DownloadMedia? downloadMediaFor(PlaybackBundle bundle, {String? preferred}) {
  final StreamInfo? stream = pickDownloadStream(bundle, preferred: preferred);
  if (stream == null) {
    return null;
  }
  final Uri? upstream = Uri.tryParse(stream.url);
  if (upstream == null) {
    return null;
  }
  final Uri? backup =
      stream.backupUrl.isEmpty ? null : Uri.tryParse(stream.backupUrl);
  return DownloadMedia(
    upstream: upstream,
    backupUpstream: backup,
    contentKeyHex: stream.protected ? bundle.contentKeyHex : '',
    definition: stream.definition,
  );
}

/// 该解析结果没有任何可下载流的用户可读原因。
String downloadUnsupportedReason(PlaybackBundle bundle) {
  final bool hlsOnly = bundle.streams.isNotEmpty &&
      bundle.streams.every((StreamInfo s) => s.hls || s.dash);
  return hlsOnly
      ? '这一集是 HLS / 分段流，暂不支持下载'
      : '这一集暂时没有可下载的画质';
}
