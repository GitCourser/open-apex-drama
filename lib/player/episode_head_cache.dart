import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../services/dlna/mp4_range.dart';
import 'video_output.dart' show kCdnUserAgent;

/// Keeps the start of one progressive MP4 in memory. The same native
/// player reads it over loopback and streams the remaining bytes on demand.
class EpisodeHeadCache {
  EpisodeHeadCache(this.source);

  static const int maxBytes = 1024 * 1024;
  static const Duration _timeout = Duration(seconds: 4);
  static final RegExp _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');

  final Uri source;
  /// 回源请求同样要带官方 UA：CDN 只认这个值，Dart 默认 UA 会被拒，
  /// 片头预取就会静默退化成「每次都走原链路」。
  final HttpClient _client = HttpClient()
    ..connectionTimeout = _timeout
    ..autoUncompress = false
    ..userAgent = kCdnUserAgent;
  static final math.Random _random = math.Random.secure();
  final String _path =
      '/${List<int>.generate(16, (_) => _random.nextInt(256)).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join()}.mp4';

  Uint8List? _head;
  int _total = 0;
  String? _etag;
  HttpServer? _server;
  bool _closed = false;

  Uri? get playableUri {
    final server = _server;
    if (server == null) return null;
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: _path,
    );
  }

  Future<void> prepare() async {
    try {
      await _prepare().timeout(_timeout);
    } catch (_) {
      await close();
    }
  }

  Future<void> _prepare() async {
    final response = await _range(0, maxBytes - 1);
    final bounds = _readRange(response);
    if (bounds == null ||
        bounds.start != 0 ||
        bounds.end != math.min(bounds.total, maxBytes) - 1) {
      throw const HttpException('Unexpected prefix range');
    }
    final String? etag = response.headers.value(HttpHeaders.etagHeader);
    if (etag != null && !etag.startsWith('W/')) _etag = etag;
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (bytes.length + chunk.length > bounds.end + 1) {
        throw const HttpException('Oversized prefix');
      }
      bytes.add(chunk);
    }
    if (_closed) return;
    final head = bytes.takeBytes();
    if (head.length != bounds.end + 1 ||
        head.length < 12 ||
        String.fromCharCodes(head.sublist(4, 8)) != 'ftyp') {
      throw const HttpException('Expected a complete MP4 prefix');
    }
    _total = bounds.total;
    _head = head;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close(force: true);
      return;
    }
    _server = server;
    server.listen((request) {
      unawaited(_serve(request).catchError((Object _) {}));
    });
  }

  Future<HttpClientResponse> _range(int start, int end) async {
    final request = await _client.getUrl(source).timeout(_timeout);
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final etag = _etag;
    if (etag != null) request.headers.set(HttpHeaders.ifRangeHeader, etag);
    return request.close().timeout(_timeout);
  }

  ({int start, int end, int total})? _readRange(HttpClientResponse response) {
    if (response.statusCode != HttpStatus.partialContent ||
        response.compressionState !=
            HttpClientResponseCompressionState.notCompressed) {
      return null;
    }
    final value = response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
    final match = _contentRange.firstMatch(value);
    if (match == null) return null;
    final start = int.parse(match[1]!);
    final end = int.parse(match[2]!);
    final total = int.parse(match[3]!);
    if (start > end || end >= total) return null;
    return (start: start, end: end, total: total);
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    final head = _head;
    if (request.uri.path != _path || head == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      await response.close();
      return;
    }
    final header = request.headers.value(HttpHeaders.rangeHeader);
    final range = parseRangeHeader(header, _total);
    if (!range.valid) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$_total');
      await response.close();
      return;
    }
    try {
      response.headers.contentType = ContentType('video', 'mp4');
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.bufferOutput = false;
      if (header != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes ${range.start}-${range.end}/$_total',
        );
      }
      response.contentLength = range.end - range.start + 1;
      if (request.method == 'GET') {
        if (range.start < head.length) {
          response.add(
            Uint8List.sublistView(
              head,
              range.start,
              math.min(range.end + 1, head.length),
            ),
          );
          await response.flush();
        }
        if (range.end >= head.length) {
          final start = math.max(range.start, head.length);
          final upstream = await _range(start, range.end);
          if (_readRange(upstream) !=
                  (start: start, end: range.end, total: _total) ||
              (_etag != null &&
                  upstream.headers.value(HttpHeaders.etagHeader) != _etag)) {
            await upstream.listen((_) {}).cancel();
            throw const HttpException('Unexpected tail range');
          }
          var remaining = range.end - start + 1;
          await response.addStream(
            upstream.timeout(_timeout).map((chunk) {
              remaining -= chunk.length;
              if (remaining < 0) throw const HttpException('Oversized tail');
              return chunk;
            }),
          );
          if (remaining != 0) throw const HttpException('Truncated tail');
        }
      }
      await response.close();
    } catch (_) {
      // Truncate the response so the player can retry the original URL.
      response.deadline = Duration.zero;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _head = null;
    _client.close(force: true);
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }
}
