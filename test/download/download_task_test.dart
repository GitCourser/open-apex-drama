import 'dart:io';
import 'dart:typed_data';

import 'package:apexduanju/services/download/download_media.dart';
import 'package:apexduanju/services/download/download_task.dart';
import 'package:flutter_test/flutter_test.dart';

import '../dlna/cenc_test_support.dart';

void main() {
  const List<int> key = <int>[
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, //
    0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
  ];
  const String keyHex = '30313233343536373839616263646566';
  const String userAgent = 'official-ua';

  late HttpServer upstream;
  late Uint8List bytes;
  int requests = 0;

  setUp(() async {
    requests = 0;
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((HttpRequest request) async {
      requests++;
      expect(
        request.headers.value(HttpHeaders.userAgentHeader),
        userAgent,
        reason: '回源必须带官方 UA',
      );
      final HttpResponse out = request.response;
      final String? range = request.headers.value(HttpHeaders.rangeHeader);
      // 取消用例需要取消落在网络等待里：每个请求稍作延迟。
      await Future<void>.delayed(const Duration(milliseconds: 30));
      if (range != null && range.startsWith('bytes=')) {
        final List<String> parts = range.substring(6).split('-');
        final int start = int.parse(parts[0]);
        final int end = parts[1].isEmpty
            ? bytes.length - 1
            : int.parse(parts[1]).clamp(start, bytes.length - 1);
        out.statusCode = HttpStatus.partialContent;
        out.headers
          ..set(HttpHeaders.contentLengthHeader, end - start + 1)
          ..set(HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${bytes.length}');
        out.add(bytes.sublist(start, end + 1));
      } else {
        out.headers
          ..set(HttpHeaders.contentLengthHeader, bytes.length)
          ..set(HttpHeaders.contentRangeHeader, 'bytes 0-${bytes.length - 1}/${bytes.length}');
        out.statusCode = HttpStatus.partialContent;
        out.add(bytes);
      }
      await out.close();
    });
  });

  tearDown(() async {
    await upstream.close(force: true);
  });

  Future<DownloadTask> task(String name, DownloadMedia media,
      {int chunkSize = 512}) async {
    final Directory dir =
        await Directory.systemTemp.createTemp('apexdl_test');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {
        // Windows 上句柄释放有延迟，删不掉就留给系统临时目录。
      }
    });
    return DownloadTask(
      media: media,
      userAgent: userAgent,
      partFile: File('${dir.path}${Platform.pathSeparator}$name.mp4.part'),
      chunkSize: chunkSize,
    );
  }

  test('加密流分块下载解密结果与整块一致（小切块跨样本边界）', () async {
    const List<List<int>> spans = <List<int>>[
      <int>[5, 10, 25, 0],
      <int>[0, 33],
      <int>[1, 49],
    ];
    // media 偏移必须用同一份 spans 计算：moov 大小随子样本表变化。
    final int offset = cencTestFile(key, spans).media;
    final (:Uint8List file, :Uint8List plain, :int media) = cencTestFile(
      key,
      spans,
      chunkOffsets: <int>[offset, offset + 73 + 8],
    );
    bytes = file;
    final DownloadTask t = await task(
      'enc',
      DownloadMedia(
        upstream: Uri.parse('http://127.0.0.1:${upstream.port}/v.mp4'),
        contentKeyHex: keyHex,
        definition: '720p',
      ),
    );
    final File done = await t.run();
    final Uint8List got = await done.readAsBytes();
    // 成品 = 整个文件（moov 被改写、媒体区被解密），长度不变。
    expect(got.length, file.length);
    // mdat 负载区与期望的明文一致。
    expect(
      Uint8List.sublistView(got, media, media + plain.length),
      plain,
    );
    // moov 里不再带加密标记（encv → avc1），与布局测试同一判据。
    final String header = String.fromCharCodes(got.take(media));
    expect(header, contains('avc1'));
    expect(header, isNot(contains('encv')));
    expect(header, isNot(contains('senc')));
    expect(done.path.endsWith('.mp4'), isTrue);
    // 小切块应产生多次请求（1MB 默认块下这个文件只要 1-2 次）。
    expect(requests, greaterThan(2));
  });

  test('明文流原样落盘，总长来自 Content-Range', () async {
    bytes = Uint8List.fromList(List<int>.generate(9000, (i) => i & 0xff));
    final DownloadTask t = await task(
      'plain',
      DownloadMedia(
        upstream: Uri.parse('http://127.0.0.1:${upstream.port}/v.mp4'),
        contentKeyHex: '',
        definition: '720p',
      ),
    );
    double? last;
    final File done = await t.run(onProgress: (p) => last = p.fraction);
    expect(await done.readAsBytes(), bytes);
    expect(last, 1.0);
  });

  test('取消任务抛 DownloadCancelled 且删除半成品', () async {
    bytes = cencTestFile(key, null).file;
    // 切到 64 字节一块，保证进度回调先于完成，取消落在网络等待里。
    final DownloadTask t = await task(
      'cancel',
      DownloadMedia(
        upstream: Uri.parse('http://127.0.0.1:${upstream.port}/v.mp4'),
        contentKeyHex: keyHex,
        definition: '720p',
      ),
      chunkSize: 64,
    );
    int rounds = 0;
    await expectLater(
      t.run(onProgress: (_) {
        rounds++;
        if (rounds == 1) {
          t.cancel();
        }
      }),
      throwsA(isA<DownloadCancelled>()),
    );
    expect(File(t.partFile.path).existsSync(), isFalse,
        reason: '取消后 .part 半成品应已删除');
  });
}
