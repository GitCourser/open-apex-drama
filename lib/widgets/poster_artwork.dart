import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';

import '../models/drama.dart';
import '../services/cover_cache.dart';
import '../services/heic_fallback.dart';
import 'gradient_artwork.dart';

enum PosterVariant { card, thumb, full }

/// 剧集封面：优先显示真实封面图（[Drama.coverUrl]），加载中/失败/
/// 无封面时回落到三色渐变生成式占位，因此任何情况下都不空屏。
class PosterArtwork extends StatelessWidget {
  const PosterArtwork({
    super.key,
    required this.drama,
    this.variant = PosterVariant.card,
  });

  final Drama drama;
  final PosterVariant variant;

  @override
  Widget build(BuildContext context) {
    final double scrim = switch (variant) {
      PosterVariant.card => 0.30,
      PosterVariant.thumb => 0.50,
      PosterVariant.full => 0.58,
    };
    final bool hasCover = drama.coverUrl.isNotEmpty;

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        // 渐变兜底永远在底层：图片加载期间与失败时自然露出。
        GradientArtwork(
          colors: drama.coverColors,
          glyph: drama.title,
          scrim: scrim,
          wordmarkOpacity: variant == PosterVariant.full ? 0.06 : 0.10,
          wordmarkScale: variant == PosterVariant.full ? 0.50 : 0.64,
        ),
        if (hasCover)
          LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              // 按布局宽度解码，但收敛到 256 像素一档（向上取整）：源图常见
              // 750~1080 宽，而桌面卡片只有一两百逻辑像素，全尺寸解码白白占
              // 内存与 UI 线程时间。收敛档位让 ImageCache 的 key 不随布局
              // 微抖（旋转/滚动/状态栏变化）漂移——横竖屏往返时各自命中
              // 之前已解码的那一份，避免整页封面重解 HEIC 造成掉帧。
              final double width = constraints.maxWidth;
              final int? cacheWidth = width.isFinite && width > 0
                  ? ((width * MediaQuery.devicePixelRatioOf(context)) / 256)
                      .ceil() *
                      256
                  : null;
              return _CoverImage(drama: drama, cacheWidth: cacheWidth);
            },
          ),
        // 真实封面压一层暗色遮罩，保证角标/标题可读（与渐变占位的 scrim 一致）。
        if (hasCover)
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: <Color>[
                  Colors.black.withValues(alpha: scrim * 0.6),
                  Colors.transparent,
                  Colors.black.withValues(alpha: scrim),
                ],
                stops: const <double>[0, 0.45, 1],
              ),
            ),
          ),
        if (variant == PosterVariant.thumb) const Center(child: _PlayGlyph()),
      ],
    );
  }
}

/// 从磁盘缓存取出的封面图；取出前与解码失败时都露出底下的渐变占位。
/// 过期重下期间先显示旧图，新图到了原地替换。
class _CoverImage extends StatefulWidget {
  const _CoverImage({required this.drama, this.cacheWidth});

  final Drama drama;
  final int? cacheWidth;

  @override
  State<_CoverImage> createState() => _CoverImageState();
}

class _CoverImageState extends State<_CoverImage> {
  StreamSubscription<File>? _subscription;
  File? _file;
  ui.Image? _fallbackImage;
  bool _fallbackStarted = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void didUpdateWidget(_CoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 列表复用同一位置的组件时换成另一部剧，要重新取图。
    if (oldWidget.drama.id != widget.drama.id ||
        oldWidget.drama.coverUrl != widget.drama.coverUrl) {
      // 新剧的旧图与回退状态都不该沿用上一部的，先收起。
      _subscription?.cancel();
      _resetFallback();
      _file = null;
      _listen();
    }
  }

  @override
  void dispose() {
    _generation++;
    _subscription?.cancel();
    _fallbackImage?.dispose();
    _fallbackImage = null;
    super.dispose();
  }

  void _resetFallback() {
    _generation++;
    _fallbackStarted = false;
    _fallbackImage?.dispose();
    _fallbackImage = null;
  }

  /// 过期时先出旧图、新图到了再替换；订阅出错只停在这里，
  /// 已经显示的封面保持不动。
  void _listen() {
    _subscription = CoverCache.instance.load(widget.drama).listen((File file) {
      if (mounted) {
        setState(() {
          _resetFallback();
          _file = file;
        });
      }
    }, onError: (Object error) {});
  }

  /// 原解码失败后的一次性回退：仅 Windows / Linux 且文件确为 HEIC 时才调
  /// 包内解码。
  Future<void> _scheduleFallback(File file) async {
    if (_fallbackStarted || !mounted) {
      return;
    }
    _fallbackStarted = true;
    final int gen = _generation;
    if (!isHeicFallbackPlatform()) {
      return;
    }
    if (!await fileLooksLikeHeic(file.path)) {
      // 原解码失败但文件不是 HEIC（真损坏 / 非该格式）：维持渐变占位。
      // 排查时这行能区分「没走回退」与「回退解码失败」。
      if (kDebugMode) {
        debugPrint('[heic-fallback] 文件头不是 HEIC，跳过包内解码：'
            '${file.path}');
      }
      return;
    }
    if (!mounted || gen != _generation) {
      return;
    }
    await _decodeViaLibheif(file, gen);
  }

  /// 调包内 libheif 解码并转成 [ui.Image]；结果落在 [_fallbackImage]。
  Future<void> _decodeViaLibheif(File file, int gen) async {
    try {
      final HeicDecodeResult result = await decodeHeicFile(file.path);
      if (!mounted || gen != _generation) {
        return;
      }
      ui.decodeImageFromPixels(
        result.rgba,
        result.width,
        result.height,
        ui.PixelFormat.rgba8888,
        (ui.Image image) {
          if (!mounted || gen != _generation) {
            image.dispose();
            return;
          }
          debugPrint(
            '[heic-fallback] 命中 libheif 包内解码 '
            '(原解码失败后回退) ${result.width}x${result.height}',
          );
          setState(() {
            _fallbackImage?.dispose();
            _fallbackImage = image;
          });
        },
      );
    } catch (error) {
      debugPrint('[heic-fallback] 包内解码失败：$error');
      // 失败维持原状：露出底层渐变占位，与原行为一致。
    }
  }

  @override
  Widget build(BuildContext context) {
    final ui.Image? fallback = _fallbackImage;
    if (fallback != null) {
      return RawImage(
        image: fallback,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
      );
    }
    final File? file = _file;
    if (file == null) {
      return const SizedBox.shrink();
    }
    return Image.file(
      file,
      cacheWidth: widget.cacheWidth,
      fit: BoxFit.cover,
      alignment: Alignment.topCenter,
      // CDN 签名 URL 失效、断网且无缓存、缓存目录不可用：静默回落渐变占位。
      // Windows / Linux 上原解码失败且文件确为 HEIC 时，改走包内 libheif。
      errorBuilder: (_, _, _) {
        _scheduleFallback(file);
        return const SizedBox.shrink();
      },
      // 加载完成前也露出渐变底，避免闪白。
      frameBuilder:
          (BuildContext context, Widget child, int? frame, bool wasLoaded) {
            if (wasLoaded || frame != null) {
              return child;
            }
            return const SizedBox.shrink();
          },
    );
  }
}

class _PlayGlyph extends StatelessWidget {
  const _PlayGlyph();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 32,
      height: 32,
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.28),
        shape: BoxShape.circle,
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.38),
          width: 0.8,
        ),
      ),
      child: const Icon(
        Icons.play_arrow_rounded,
        size: 18,
        color: Colors.white,
      ),
    );
  }
}
