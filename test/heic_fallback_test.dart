// HEIC 封面回退专项测试：格式判定 + 封面组件的回退、复用与资源释放行为。
// FFI→libheif 链路依赖随包 DLL，这里通过测试注入验证组件生命周期与状态管理。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:apexduanju/models/drama.dart';
import 'package:apexduanju/data/mappers.dart' show paletteFor;
import 'package:apexduanju/services/heic_fallback.dart';
import 'package:apexduanju/services/cover_cache.dart';
import 'package:apexduanju/widgets/poster_artwork.dart';

Drama _testDrama(String id, {String coverUrl = 'http://example.com/c.heic'}) {
  return Drama(
    id: id,
    title: '测试剧$id',
    kind: '短剧',
    category: '短剧',
    tags: const <String>['短剧'],
    episodes: 1,
    rating: 0,
    viewers: '',
    description: '',
    coverColors: paletteFor('测试剧$id'),
    episodeTitles: const <String>[],
    coverUrl: coverUrl,
  );
}

HeicDecodeResult _rgbaResult(int width, int height) {
  return HeicDecodeResult(
    width: width,
    height: height,
    rgba: Uint8List(width * height * 4)..fillRange(0, width * height * 4, 255),
  );
}

Future<void> _settleRealIo(WidgetTester tester, {int rounds = 8}) async {
  for (int i = 0; i < rounds; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await tester.pump();
  }
}

/// 标准 ftyp 盒：size(4) + 'ftyp'(4) + major_brand(4) + minor_version(4) + 兼容品牌。
Uint8List _ftypBox({
  String major = 'heic',
  List<String> minorVersion = const ['\u0000\u0000\u0000\u0000'],
  List<String> compat = const [],
}) {
  final Uint8List b = Uint8List(16 + compat.length * 4);
  final int size = b.length;
  b[0] = (size >> 24) & 0xFF;
  b[1] = (size >> 16) & 0xFF;
  b[2] = (size >> 8) & 0xFF;
  b[3] = size & 0xFF;
  b.setAll(4, 'ftyp'.codeUnits);
  b.setAll(8, major.codeUnits);
  for (int i = 0; i < minorVersion.length; i++) {
    b.setAll(12 + i * 4, minorVersion[i].codeUnits);
  }
  for (int i = 0; i < compat.length; i++) {
    b.setAll(16 + i * 4, compat[i].codeUnits);
  }
  return b;
}

void main() {
  group('looksLikeHeic 格式判定', () {
    test('主要品牌 heic/mif1 直接命中', () {
      expect(looksLikeHeic(_ftypBox(major: 'heic')), isTrue);
      expect(looksLikeHeic(_ftypBox(major: 'mif1')), isTrue);
      expect(looksLikeHeic(_ftypBox(major: 'heix')), isTrue);
    });

    test('主要品牌是通用值、兼容品牌含 heic 也命中', () {
      expect(
        looksLikeHeic(_ftypBox(major: 'mp42', compat: ['isom', 'heic'])),
        isTrue,
      );
    });

    test('纯 MP4（isom/mp42，无 HEIF 品牌）不命中', () {
      expect(
        looksLikeHeic(_ftypBox(major: 'isom', compat: ['mp42'])),
        isFalse,
      );
    });

    test('minor_version 字段恰好是品牌字节时不误判', () {
      // 偏移 12 是 minor_version 而非兼容品牌，不应被当成 heic 命中。
      expect(
        looksLikeHeic(_ftypBox(major: 'isom', minorVersion: ['heic'])),
        isFalse,
      );
    });

    test('JPEG 头（FF D8 FF）不命中', () {
      final Uint8List jpeg = Uint8List(16);
      jpeg[0] = 0xFF;
      jpeg[1] = 0xD8;
      jpeg[2] = 0xFF;
      expect(looksLikeHeic(jpeg), isFalse);
    });

    test('截断到不足 12 字节不命中', () {
      expect(looksLikeHeic(_ftypBox().sublist(0, 8)), isFalse);
      expect(looksLikeHeic(Uint8List(0)), isFalse);
    });

    test('ftyp 盒长度异常（超上限）不命中', () {
      final Uint8List bad = _ftypBox(major: 'isom');
      bad[0] = 0x7F;
      bad[1] = 0xFF;
      bad[2] = 0xFF;
      bad[3] = 0xFF; // 盒长声明为超大值
      expect(looksLikeHeic(bad), isFalse);
    });

    test('fileLooksLikeHeic：真实 JPEG 文件不命中', () async {
      final File f = File(
        '${Directory.systemTemp.path}/heic_test_jpg.bin',
      );
      await f.writeAsBytes(<int>[0xFF, 0xD8, 0xFF, 0xE0, ...List.filled(32, 0)]);
      addTearDown(f.delete);
      expect(await fileLooksLikeHeic(f.path), isFalse);
    });

    test('fileLooksLikeHeic：不存在的文件按非 HEIC 处理', () async {
      expect(await fileLooksLikeHeic('Z:/no/such/file.heic'), isFalse);
    });
  });

  group('平台判据与 shim 路径', () {
    test('Windows 与 Linux 启用回退，macOS / 移动端不启用', () {
      expect(heicFallbackEnabledFor(isWindows: true, isLinux: false), isTrue);
      expect(heicFallbackEnabledFor(isWindows: false, isLinux: true), isTrue);
      expect(heicFallbackEnabledFor(isWindows: false, isLinux: false), isFalse);
    });

    test('Windows 只尝试裸文件名', () {
      expect(
        heicShimCandidates(isWindows: true, executablePath: 'C:/app/x.exe'),
        <String>['heifshim.dll'],
      );
    });

    test('Linux 先试 bundle/lib 绝对路径，再退回裸文件名', () {
      const String exe = '/opt/apex/apexduanju';
      final List<String> candidates =
          heicShimCandidates(isWindows: false, executablePath: exe);
      expect(candidates.length, 2);
      expect(
        candidates.first,
        '${File(exe).parent.path}/lib/libheifshim.so',
      );
      expect(candidates.last, 'libheifshim.so');
    });
  });

  group('封面组件回退行为', () {
    testWidgets('解码失败且非 HEIC 文件时保持渐变占位，不影响页面',
        (WidgetTester tester) async {
      // 注入一个吐出坏图文件的假缓存：Image.file 解码失败 → 走回退判定
      // → 文件非 HEIC → 不调用包内解码 → 露出底层渐变占位。
      // 唯一文件名：解码器可能仍持句柄，teardown 删除会失败；留给系统临时目录清理。
      final File bad = File(
        '${Directory.systemTemp.path}/heic_test_bad_'
        '${DateTime.now().microsecondsSinceEpoch}.bin',
      );
      await tester.runAsync(() async {
        await bad.writeAsBytes(List<int>.filled(64, 0x00));
      });
      final Drama drama = Drama(
        id: 't1',
        title: '测试剧',
        kind: '短剧',
        category: '短剧',
        tags: const <String>['短剧'],
        episodes: 1,
        rating: 0,
        viewers: '',
        description: '',
        coverColors: paletteFor('测试剧'),
        episodeTitles: const <String>[],
        coverUrl: 'http://example.com/cover.jpg',
      );
      final CoverCache original = CoverCache.instance;
      CoverCache.instance = CoverCache.forTesting(
        (String url, String key) => Stream<File>.value(File(bad.path)),
      );
      addTearDown(() => CoverCache.instance = original);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox.expand(child: PosterArtwork(drama: drama)),
          ),
        ),
      );
      // 固定帧数代替 pumpAndSettle：坏图文件的解码重试可能持续排帧。
      await tester.pump();
      // runAsync 让真实 I/O（文件头读取）能完成，再回 fakeAsync 收帧。
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      // 渐变占位仍然存在（GradientArtwork 未被破坏），页面不崩溃。
      expect(tester.takeException(), isNull);
    });

    testWidgets('HEIC 回退复用换剧会重置并释放旧 ui.Image，且新剧可再次回退',
        (WidgetTester tester) async {
      await tester.runAsync(() async {
        final int ts = DateTime.now().microsecondsSinceEpoch;
        final File fileA = File('${Directory.systemTemp.path}/heic_a_$ts.heic');
        final File fileB = File('${Directory.systemTemp.path}/heic_b_$ts.heic');
        await fileA.writeAsBytes(_ftypBox(major: 'heic'));
        await fileB.writeAsBytes(_ftypBox(major: 'heic'));

        final CoverCache originalCache = CoverCache.instance;
        CoverCache.instance = CoverCache.forTesting(
          (String url, String key) =>
              Stream<File>.value(key == 'cover:a' ? fileA : fileB),
        );
        heicFallbackPlatformOverride = () => true;
        heicDecoderOverride = (String path) async =>
            path == fileA.path ? _rgbaResult(2, 2) : _rgbaResult(4, 3);
        addTearDown(() {
          CoverCache.instance = originalCache;
          heicFallbackPlatformOverride = null;
          heicDecoderOverride = null;
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox.expand(child: PosterArtwork(drama: _testDrama('a'))),
            ),
          ),
        );
        await _settleRealIo(tester);

        final RawImage rawA = tester.widget<RawImage>(find.byType(RawImage));
        final ui.Image imageA = rawA.image!;
        expect(imageA.width, 2);
        expect(imageA.height, 2);
        expect(imageA.debugDisposed, isFalse);

        // 同位置复用到 B 剧：A 剧的 ui.Image 应被释放，且 B 剧重新走 HEIC 回退。
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox.expand(child: PosterArtwork(drama: _testDrama('b'))),
            ),
          ),
        );
        expect(imageA.debugDisposed, isTrue);
        await _settleRealIo(tester);

        final RawImage rawB = tester.widget<RawImage>(find.byType(RawImage));
        final ui.Image imageB = rawB.image!;
        expect(imageB.width, 4);
        expect(imageB.height, 3);
        expect(imageB.debugDisposed, isFalse);

        // 卸载组件：B 剧的 ui.Image 也应释放。
        await tester.pumpWidget(const SizedBox.shrink());
        expect(imageB.debugDisposed, isTrue);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('换剧前在途的 HEIC 解码晚返回时不会覆盖新剧封面',
        (WidgetTester tester) async {
      await tester.runAsync(() async {
        final int ts = DateTime.now().microsecondsSinceEpoch;
        final File fileA = File('${Directory.systemTemp.path}/heic_race_a_$ts.heic');
        final File fileB = File('${Directory.systemTemp.path}/heic_race_b_$ts.heic');
        await fileA.writeAsBytes(_ftypBox(major: 'heic'));
        await fileB.writeAsBytes(List<int>.filled(64, 0x00)); // B 为非 HEIC 坏图

        final Completer<HeicDecodeResult> slowDecodeA =
            Completer<HeicDecodeResult>();
        final Completer<void> decodeStarted = Completer<void>();
        final CoverCache originalCache = CoverCache.instance;
        CoverCache.instance = CoverCache.forTesting(
          (String url, String key) =>
              Stream<File>.value(key == 'cover:a' ? fileA : fileB),
        );
        heicFallbackPlatformOverride = () => true;
        heicDecoderOverride = (String path) {
          if (!decodeStarted.isCompleted) {
            decodeStarted.complete();
          }
          return slowDecodeA.future;
        };
        addTearDown(() {
          CoverCache.instance = originalCache;
          heicFallbackPlatformOverride = null;
          heicDecoderOverride = null;
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox.expand(child: PosterArtwork(drama: _testDrama('a'))),
            ),
          ),
        );
        await _settleRealIo(tester);
        expect(decodeStarted.isCompleted, isTrue);

        // A 尚未解码完成即切换到 B。
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox.expand(child: PosterArtwork(drama: _testDrama('b'))),
            ),
          ),
        );
        await tester.pump();

        // 此时让 A 的延迟解码结果返回，应被丢弃、不能污染 B。
        slowDecodeA.complete(_rgbaResult(2, 2));
        await _settleRealIo(tester);

        expect(find.byType(RawImage), findsNothing);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('Linux 分支：HEIC 封面原解码失败后走包内解码并出图',
        (WidgetTester tester) async {
      await tester.runAsync(() async {
        final int ts = DateTime.now().microsecondsSinceEpoch;
        final File file = File('${Directory.systemTemp.path}/heic_linux_$ts.heic');
        await file.writeAsBytes(_ftypBox(major: 'heic', compat: ['mif1']));

        final CoverCache originalCache = CoverCache.instance;
        CoverCache.instance = CoverCache.forTesting(
          (String url, String key) => Stream<File>.value(file),
        );
        // Linux 上 isHeicFallbackPlatform() 为真；这里用同样的判据注入，
        // 让「平台放行 → 文件头判定 → 包内解码 → 出图」整条链路都可断言。
        int decodeCalls = 0;
        heicFallbackPlatformOverride = () => heicFallbackEnabledFor(
              isWindows: false,
              isLinux: true,
            );
        heicDecoderOverride = (String path) async {
          decodeCalls++;
          expect(path, file.path);
          return _rgbaResult(3, 2);
        };
        addTearDown(() {
          CoverCache.instance = originalCache;
          heicFallbackPlatformOverride = null;
          heicDecoderOverride = null;
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox.expand(child: PosterArtwork(drama: _testDrama('l'))),
            ),
          ),
        );
        await _settleRealIo(tester);

        expect(decodeCalls, 1);
        final RawImage raw = tester.widget<RawImage>(find.byType(RawImage));
        expect(raw.image!.width, 3);
        expect(raw.image!.height, 2);
        expect(tester.takeException(), isNull);
      });
    });
  });
}
