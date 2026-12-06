import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

/// HEIC 封面回退解码（Windows / Linux）。
///
/// Windows（Win10 LTSC 2021）未装 HEIF/HEVC 扩展时，Flutter 对 HEIC 封面的
/// WIC 解码会失败（0x88982F8B）；Linux 桌面 Flutter 引擎不带 HEIF 解码器，
/// 直接抛 `Invalid image data`。两个平台都用随包分发的 libheif + libde265
/// （Windows 见 windows/heic_dlls/，Linux 见 linux/heic_so/）在应用内完成
/// 解码，产出 RGBA 像素。
///
/// 只做解码：两者都是纯解码构建（libde265 1.1.3 + libheif v1.23.2，
/// 除 libde265 外所有编解码插件关闭，构建开关见 tool/build_heic_dlls.md）。
///
@visibleForTesting
const List<String> kHeicBrands = <String>[
  'heic', 'heix', 'heim', 'heis', 'hevc', 'hevx', 'mif1', 'msf1', 'mif2',
];

bool _isHeifBrand(List<int> bytes, int offset) {
  if (offset + 4 > bytes.length) {
    return false;
  }
  final String brand = String.fromCharCodes(bytes.sublist(offset, offset + 4));
  return kHeicBrands.contains(brand);
}

/// 判断文件头是否为 HEIF/HEIC 容器（ftyp 品牌盒）。
///
/// 除主要品牌（偏移 8）外还扫描兼容品牌列表：部分封装器把 `heic`/`mif1`
/// 只写进 compatible_brands，主要品牌是 `mp42` 之类的通用值。
bool looksLikeHeic(Uint8List header) {
  if (header.length < 12) {
    return false;
  }
  if (String.fromCharCodes(header.sublist(4, 8)) != 'ftyp') {
    return false;
  }
  if (_isHeifBrand(header, 8)) {
    return true;
  }
  // ftyp 盒总长（大端 32 位）在偏移 0；偏移 12 是 4 字节 minor_version，
  // 兼容品牌列表从偏移 16 起、每 4 字节一个。
  final int boxSize =
      (header[0] << 24) | (header[1] << 16) | (header[2] << 8) | header[3];
  if (boxSize < 20 || boxSize > 1024) {
    return false; // 正常 ftyp 只有几十字节；上限防呆。
  }
  final int end = boxSize < header.length ? boxSize : header.length;
  for (int offset = 16; offset + 4 <= end; offset += 4) {
    if (_isHeifBrand(header, offset)) {
      return true;
    }
  }
  return false;
}

/// 快速读文件头并判断是否 HEIC；读失败按非 HEIC 处理。
///
/// 读 64 字节以覆盖兼容品牌列表较长的封装器。
Future<bool> fileLooksLikeHeic(String path) async {
  try {
    final RandomAccessFile f = await File(path).open();
    try {
      final Uint8List header = await f.read(64);
      return looksLikeHeic(header);
    } finally {
      await f.close();
    }
  } catch (_) {
    return false;
  }
}

/// 解码结果：RGBA 像素与尺寸。
class HeicDecodeResult {
  const HeicDecodeResult({
    required this.width,
    required this.height,
    required this.rgba,
  });

  final int width;
  final int height;
  final Uint8List rgba;
}

/// 当前运行平台是否启用 HEIC 回退解码；测试可通过 [heicFallbackPlatformOverride] 覆盖。
@visibleForTesting
bool Function()? heicFallbackPlatformOverride;

/// 测试用解码器覆盖，避免在无 DLL 的 CI 环境下触发 FFI。
@visibleForTesting
Future<HeicDecodeResult> Function(String path)? heicDecoderOverride;

/// 当前是否处于支持 HEIC 回退的平台（Windows / Linux）。
bool isHeicFallbackPlatform() {
  final bool Function()? override = heicFallbackPlatformOverride;
  return override != null ? override() : heicFallbackEnabledFor();
}

/// 平台判据本体；参数可注入，便于在任意宿主上覆盖 Linux 分支。
///
/// macOS 不走这里：系统自带 HEIF 解码，Flutter 的 CoreImage 路径可用。
@visibleForTesting
bool heicFallbackEnabledFor({bool? isWindows, bool? isLinux}) {
  return (isWindows ?? Platform.isWindows) || (isLinux ?? Platform.isLinux);
}

/// shim 动态库的候选路径，按顺序尝试。
///
/// Linux 先按 bundle 根目录下的 `lib/` 拼绝对路径——`INSTALL_BUNDLE_LIB_DIR`
/// 就是 `<bundle>/lib`，而 `Platform.resolvedExecutable` 是 `<bundle>/apexduanju`；
/// 再用裸文件名交给系统默认搜索（开发期 `flutter run` 时未必已装到 bundle）。
/// Windows 沿用裸文件名：进程目录已在搜索路径里，且安装器把 DLL 放在 exe 旁。
@visibleForTesting
List<String> heicShimCandidates({
  required bool isWindows,
  required String executablePath,
}) {
  if (isWindows) {
    return const <String>['heifshim.dll'];
  }
  final String exeDir = File(executablePath).parent.path;
  return <String>['$exeDir/lib/libheifshim.so', 'libheifshim.so'];
}

/// 解码一个 HEIC 文件。在后台 isolate 里执行，失败抛 [HeicDecodeException]。
///
/// 只在 [isHeicFallbackPlatform] 为真的平台调用（调用方先判平台）。
Future<HeicDecodeResult> decodeHeicFile(String path) {
  final Future<HeicDecodeResult> Function(String path)? override =
      heicDecoderOverride;
  if (override != null) {
    return override(path);
  }
  return Isolate.run(() => _decodeOnIsolate(path));
}

class HeicDecodeException implements Exception {
  HeicDecodeException(this.message);
  final String message;

  @override
  String toString() => 'HeicDecodeException: $message';
}

// ---------------------------------------------------------------------------
// isolate 内的 FFI 调用：走随包的 heifshim（见 tool/build_heic_dlls.md）。
//
// 为什么不直接调 libheif：libheif 的所有 C API 都按值返回 heif_error 结构体，
// Dart FFI 在 Windows AOT（release）下走该 ABI 会访问违例（JIT 正常）。shim
// 把错误摊平成 int + 错误消息缓冲，全部平坦签名，两个平台的源码是同一份。
// ---------------------------------------------------------------------------

/// 解码会话句柄（shim 内部的 ShimSession*）。
const int _kErrBufCap = 512;

typedef _DecodeC = IntPtr Function(Pointer<Uint8> data, IntPtr size,
    Pointer<Int32> outW, Pointer<Int32> outH, Pointer<Uint8> errbuf,
    IntPtr errCap);
typedef _DecodeDart = int Function(Pointer<Uint8> data, int size,
    Pointer<Int32> outW, Pointer<Int32> outH, Pointer<Uint8> errbuf, int errCap);
typedef _CopyC = Int32 Function(IntPtr session, Pointer<Uint8> dst, IntPtr len);
typedef _CopyDart = int Function(int session, Pointer<Uint8> dst, int len);
typedef _ReleaseC = Void Function(IntPtr session);
typedef _ReleaseDart = void Function(int session);

/// 解码结果的像素数上限（16384 x 16384）；超出按损坏文件处理，防超大分配。
const int _kMaxPixels = 1 << 28;

/// 按 [heicShimCandidates] 的顺序加载 shim，全部失败时抛最后一个错误。
DynamicLibrary _openShim() {
  final List<String> candidates = heicShimCandidates(
    isWindows: Platform.isWindows,
    executablePath: Platform.resolvedExecutable,
  );
  Object? lastError;
  for (final String candidate in candidates) {
    try {
      return DynamicLibrary.open(candidate);
    } catch (error) {
      lastError = error;
    }
  }
  throw HeicDecodeException('无法加载 heifshim（${candidates.join(', ')}）：'
      '$lastError');
}

HeicDecodeResult _decodeOnIsolate(String path) {
  final DynamicLibrary lib = _openShim();
  final _DecodeDart decode = lib
      .lookupFunction<_DecodeC, _DecodeDart>('heifshim_decode');
  final _CopyDart copyRgba = lib
      .lookupFunction<_CopyC, _CopyDart>('heifshim_copy_rgba');
  final _ReleaseDart release = lib
      .lookupFunction<_ReleaseC, _ReleaseDart>('heifshim_release');

  final Uint8List bytes = _readFileSync(path);
  final Pointer<Uint8> data = malloc<Uint8>(bytes.length);
  final Pointer<Int32> outW = malloc<Int32>();
  final Pointer<Int32> outH = malloc<Int32>();
  // 置零：shim 用 strncpy_s 写错误消息，缓冲区保证以 NUL 结尾。
  final Pointer<Uint8> errbuf = calloc<Uint8>(_kErrBufCap);
  Pointer<Uint8>? dst;
  int session = 0;
  try {
    data.asTypedList(bytes.length).setAll(0, bytes);
    session = decode(data, bytes.length, outW, outH, errbuf, _kErrBufCap);
    if (session == 0) {
      throw HeicDecodeException(
          errbuf.cast<Utf8>().toDartString());
    }
    final int width = outW.value;
    final int height = outH.value;
    if (width <= 0 || height <= 0 || width * height > _kMaxPixels) {
      throw HeicDecodeException('尺寸异常：${width}x$height');
    }
    final int rgbaLen = width * height * 4;
    dst = malloc<Uint8>(rgbaLen);
    final int rc = copyRgba(session, dst, rgbaLen);
    if (rc != 0) {
      throw HeicDecodeException('copy_rgba rc=$rc');
    }
    return HeicDecodeResult(
      width: width,
      height: height,
      rgba: Uint8List.fromList(dst.asTypedList(rgbaLen)),
    );
  } finally {
    // 会话引用了输入缓冲区（without_copy），必须先释放会话再释放缓冲区。
    if (session != 0) {
      release(session);
    }
    calloc.free(errbuf);
    malloc
      ..free(data)
      ..free(outW)
      ..free(outH);
    if (dst != null) {
      malloc.free(dst);
    }
  }
}

Uint8List _readFileSync(String path) {
  final RandomAccessFile f = File(path).openSync();
  try {
    return f.readSync(f.lengthSync());
  } finally {
    f.closeSync();
  }
}
