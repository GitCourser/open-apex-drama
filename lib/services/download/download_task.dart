import 'dart:io';
import 'dart:typed_data';

import '../dlna/cenc/cenc_layout.dart';
import '../dlna/cenc/cenc_media.dart';
import '../dlna/mp4_range.dart';
import 'download_media.dart';

/// 下载任务被取消。
class DownloadCancelled implements Exception {
  const DownloadCancelled();
}

/// 下载目标没有可下载的流（HLS / DASH / 无密钥等）。
class DownloadUnsupported implements Exception {
  const DownloadUnsupported(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

/// 下载进度快照：字节与总长（未知为 0）。
class DownloadProgress {
  const DownloadProgress({required this.bytes, required this.total});

  final int bytes;
  final int total;

  /// 0.0 ~ 1.0；总长未知时返回 0。
  double get fraction => total <= 0 ? 0 : (bytes / total).clamp(0.0, 1.0);
}

/// 一个分集的下载引擎：回源（官方 UA）→ 解密 → 原子落盘。
///
/// 产物是已解密的标准 MP4：
/// - 明文流直接流式转发写盘；
/// - CENC 加密流先按 Range 取 `moov` 建立解密布局，再按固定块下载，
///   每块 `CencLayout.apply` 就地解密后追加写盘（`apply` 对任意偏移与
///   跨样本边界的块都正确，与投屏转发用的是同一份实现）。
///
/// 写盘用 `.part` 中间名，全部成功后原子 rename，残留不会被视为成品。
class DownloadTask {
  DownloadTask({
    required this.media,
    required this.userAgent,
    required this.partFile,
    this.chunkSize = 1 << 20,
    HttpClient? client,
  }) : _clientFactory = client == null ? null : (() => client);

  final DownloadMedia media;
  final String userAgent;
  final File partFile;

  /// 分块大小：加密流按此切块逐块解密（必须能被 `apply` 处理任意边界，
  /// 该实现满足），同时限制单次内存占用。
  final int chunkSize;

  final HttpClient Function()? _clientFactory;

  bool _cancelled = false;
  bool _ran = false;

  /// 取消任务：下一次网络往返或写盘前会抛 [DownloadCancelled]。
  void cancel() => _cancelled = true;

  /// 执行下载；[onProgress] 每 块 回调一次。成功返回成品文件。
  Future<File> run({void Function(DownloadProgress)? onProgress}) async {
    if (_ran) {
      throw StateError('同一个任务只能运行一次');
    }
    _ran = true;
    final HttpClient client = (_clientFactory ?? HttpClient.new)()
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 5)
      ..autoUncompress = false;
    try {
      final List<Uri> candidates = <Uri>[
        media.upstream,
        if (media.backupUpstream != null) media.backupUpstream!,
      ];
      await partFile.parent.create(recursive: true);
      if (media.encrypted) {
        await _runEncrypted(client, candidates, onProgress);
      } else {
        await _runPlain(client, candidates, onProgress);
      }
      final File done = File(_stripPart(partFile.path));
      try {
        await partFile.rename(done.path);
      } on FileSystemException {
        // Windows 上目标被占用等极端情况：内容已完整，保留 .part 也不安全，
        // 直接删除半成品并上抛。
        try {
          await partFile.delete();
        } catch (_) {}
        rethrow;
      }
      return done;
    } on DownloadCancelled {
      // 取消不留半成品，避免残留被扫描成进行中的任务。
      try {
        await partFile.delete();
      } catch (_) {}
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  /// 加密流：建布局后分块下载，逐块解密写盘。
  Future<void> _runEncrypted(
    HttpClient client,
    List<Uri> candidates,
    void Function(DownloadProgress)? onProgress,
  ) async {
    final RandomAccessFile out = await partFile.open(mode: FileMode.write);
    try {
      final CencLayout layout = await loadCencLayout(
        fetch: (int start, int end) => _rangeFetch(client, candidates, start, end),
        key: decodeContentKey(media.contentKeyHex),
      );
      _checkCancelled();
      final int total = layout.total;
      int position = 0;
      while (position < total) {
        final int end =
            (position + chunkSize < total ? position + chunkSize : total) - 1;
        final RangeChunk chunk = await _rangeFetch(client, candidates, position, end);
        _checkCancelled();
        final Uint8List data = chunk.bytes;
        layout.apply(position, data);
        await out.writeFrom(data);
        position += data.length;
        onProgress?.call(DownloadProgress(bytes: position, total: total));
      }
    } finally {
      await out.close();
    }
  }

  /// 明文流：逐块 GET（带 Range 从 0 开始，拿到 Content-Range 报总长）。
  Future<void> _runPlain(
    HttpClient client,
    List<Uri> candidates,
    void Function(DownloadProgress)? onProgress,
  ) async {
    final IOSink out = partFile.openWrite();
    try {
      int received = 0;
      int total = 0;
      try {
        // 边下边写流式响应；主地址断流时不重试已写部分（半成品会留下，
        // 由调用方清理），直接上抛让用户重下。
        await for (final List<int> chunk
            in _openStream(client, candidates, (int t) {
          total = t;
        })) {
          _checkCancelled();
          out.add(chunk);
          received += chunk.length;
          onProgress?.call(DownloadProgress(bytes: received, total: total));
        }
        await out.flush();
      } on DownloadCancelled {
        rethrow;
      } catch (error) {
        // 与加密路径的错误文案保持一致，不把 HttpException 原文甩给用户。
        throw DownloadUnsupported('无法连接视频服务器：$error');
      }
    } finally {
      await out.close();
    }
  }

  Stream<List<int>> _openStream(
    HttpClient client,
    List<Uri> candidates,
    void Function(int total) onTotal,
  ) async* {
    Object? failure;
    for (final Uri uri in candidates) {
      try {
        final HttpClientResponse response = await _request(
          client, uri, 'bytes=0-');
        if (response.statusCode != HttpStatus.partialContent &&
            response.statusCode != HttpStatus.ok) {
          final int status = response.statusCode;
          await response.listen((_) {}).cancel();
          throw HttpException('HTTP $status', uri: uri);
        }
        final String? range = response.headers.value(HttpHeaders.contentRangeHeader);
        if (range != null) {
          final int slash = range.lastIndexOf('/');
          final int? total = slash < 0 ? null : int.tryParse(range.substring(slash + 1));
          if (total != null) {
            onTotal(total);
          }
        }
        yield* response;
        return;
      } on DownloadCancelled {
        rethrow;
      } catch (error) {
        failure = error;
      }
    }
    throw DownloadUnsupported('无法连接视频服务器：$failure');
  }

  Future<HttpClientResponse> _request(
    HttpClient client,
    Uri uri,
    String range,
  ) async {
    final HttpClientRequest request =
        await client.getUrl(uri).timeout(const Duration(seconds: 10));
    request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(HttpHeaders.rangeHeader, range);
    final HttpClientResponse response =
        await request.close().timeout(const Duration(seconds: 30));
    return response;
  }

  Future<RangeChunk> _rangeFetch(
    HttpClient client,
    List<Uri> candidates,
    int start,
    int end,
  ) async {
    Object? failure;
    for (final Uri uri in candidates) {
      try {
        final HttpClientResponse response =
            await _request(client, uri, 'bytes=$start-$end');
        if (response.statusCode != HttpStatus.partialContent) {
          final int status = response.statusCode;
          await response.listen((_) {}).cancel();
          throw HttpException('HTTP $status', uri: uri);
        }
        final BytesBuilder buffer = BytesBuilder(copy: true);
        await for (final List<int> chunk in response) {
          _checkCancelled();
          buffer.add(chunk);
        }
        final int total = _totalOf(response) ?? end + 1;
        return RangeChunk(buffer.takeBytes(), total);
      } on DownloadCancelled {
        rethrow;
      } catch (error) {
        failure = error;
      }
    }
    throw DownloadUnsupported('无法连接视频服务器：$failure');
  }

  static int? _totalOf(HttpClientResponse response) {
    final String? range =
        response.headers.value(HttpHeaders.contentRangeHeader);
    if (range != null) {
      final int slash = range.lastIndexOf('/');
      if (slash >= 0) {
        final int? total = int.tryParse(range.substring(slash + 1));
        if (total != null) {
          return total;
        }
      }
    }
    return response.contentLength >= 0 ? response.contentLength : null;
  }

  void _checkCancelled() {
    if (_cancelled) {
      throw const DownloadCancelled();
    }
  }

  static String _stripPart(String path) {
    const String suffix = '.part';
    return path.endsWith(suffix)
        ? path.substring(0, path.length - suffix.length)
        : path;
  }
}
