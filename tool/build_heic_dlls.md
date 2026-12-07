# HEIC 回退：libheif / libde265 原生库构建记录

`windows/heic_dlls/` 下的 DLL 与 `linux/heic_so/` 下的 .so 都随仓库分发（预编译
产物，CI 与本机构建都直接拷贝，无需重编）；升级 libheif/libde265 版本时按下方
命令重编后替换。

## 库版本与来源

| 库 | 版本 | 来源 | 本地源码 |
| --- | --- | --- | --- |
| libde265 | v1.1.3 | github.com/strukturag/libde265 tag `v1.1.3` | `third_party-heic/libde265` |
| libheif | v1.23.2 | github.com/strukturag/libheif tag `v1.23.2` | `third_party-heic/libheif` |

说明：目标机实测的是 pillow-heif 轮子内置的 libheif 1.23.7 / libde265 1.1.3；
libheif 1.23.7 上游并无此 tag（1.23.2 为当前最新），属 pillow-heif 自行标记。
本项目使用上游 v1.23.2 + libde265 v1.1.3，解码能力与实测样本一致（HEVC/HEIC 静态图）。

## 构建工具链（本机）

- VS2022（`D:/APP/MVS2022`）自带 CMake：`Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe`
- MSVC x64（v143），产物为 MSVC ABI，依赖的 CRT 与应用其余部分一致（打包脚本已 app-local）。

## 构建命令

```bash
CMAKE="D:/APP/MVS2022/Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe"

# libde265：只开解码器
cmake -S libde265 -B build-de265 -G "Visual Studio 17 2022" -A x64 \
  -DENABLE_SDL=OFF -DENABLE_ENCODER=OFF -DENABLE_DECODER=ON \
  -DENABLE_SHERLOCK265=OFF -DENABLE_INTERNAL_DEVELOPMENT_TOOLS=OFF \
  -DBUILD_SHARED_LIBS=ON -DBUILD_TESTING=OFF
cmake --build build-de265 --config Release -- /m

# libheif：libde265 内置，其余编解码器/示例/测试全关
# （inc/ 为合并头文件目录：libde265 源码头 + build-de265 生成的 de265-version.h）
cmake -S libheif -B build-heif -G "Visual Studio 17 2022" -A x64 \
  -DWITH_LIBDE265=ON -DLIBDE265_INCLUDE_DIR=inc \
  -DLIBDE265_LIBRARY=build-de265/libde265/Release/de265.lib \
  -DWITH_X265=OFF -DWITH_KVAZAAR=OFF -DWITH_AOM_DECODER=OFF -DWITH_AOM_ENCODER=OFF \
  -DWITH_DAV1D=OFF -DWITH_JPEG_DECODER=OFF -DWITH_JPEG_ENCODER=OFF \
  -DWITH_FFMPEG_DECODER=OFF -DWITH_OPENJPH_DECODER=OFF -DWITH_OPENJPH_ENCODER=OFF \
  -DWITH_LIBSHARPYUV=OFF -DWITH_UNCOMPRESSED_CODEC=OFF -DWITH_WEBCODECS=OFF \
  -DWITH_EXAMPLES=OFF -DBUILD_TESTING=OFF -DBUILD_DOCUMENTATION=OFF \
  -DWITH_GDK_PIXBUF=OFF -DENABLE_PLUGIN_LOADING=OFF -DBUILD_SHARED_LIBS=ON
cmake --build build-heif --config Release -- /m
```

产物：

- `build-de265/libde265/Release/libde265.dll`（约 368 KB）
- `build-heif/libheif/Release/heif.dll`（约 1.4 MB）

## heifshim.dll

Dart 不直接调 `heif.dll`：libheif 的 C API 都按值返回 `heif_error` 结构体，
Dart FFI 在 Windows AOT（release）下走该 ABI 会访问违例（JIT 下正常）。
`windows/heic_dlls/heifshim.c` 用 MSVC 把它摊平成 3 个平坦导出函数：
`heifshim_decode`（返回会话句柄）、`heifshim_copy_rgba`、`heifshim_release`。
源码随仓库分发，改动接口后按下式重编并替换 DLL（`inc/` 同上，另需 libheif
构建出的 `heif.lib` 导入库）：

```bat
call "<VS>\VC\Auxiliary\Build\vcvars64.bat"
cl /nologo /utf-8 /LD /O2 /I inc heifshim.c /link /DLL /OUT:heifshim.dll build-heif\libheif\Release\heif.lib
```

`/utf-8` 不能省：源码里有中文注释，MSVC 在中文系统上默认按 GBK 读源文件，
会错位吞掉换行、把下一行代码并进注释，报出一串与实际代码对不上的
「未声明的标识符」。

核对产物：`dumpbin /EXPORTS heifshim.dll` 应只有 `heifshim_decode`、
`heifshim_copy_rgba`、`heifshim_release` 三个导出。

`heif_context_read_from_memory_without_copy` 不拷贝输入：`heifshim_decode`
返回后到 `heifshim_release` 之前，调用方必须保持输入缓冲区有效（Dart 侧在
`finally` 里先 `release` 再释放缓冲区）。

## Linux（`linux/heic_so/`）

Linux 桌面 Flutter 引擎不带 HEIF 解码器（`Invalid image data`），与 Windows 一样
用随包的 libheif + libde265 兜底。**同一份 `heifshim.c`** 编译，只有导出宏
（`__declspec(dllexport)` → `__attribute__((visibility("default")))`）与
`strncpy_s` → `snprintf` 按平台分支，Dart 侧零改动。

工具链：Ubuntu 20.04，**libheif 必须用 clang 编**——它用 C++20 的
`bool operator!=(...) const = default`，Ubuntu 20.04 的 GCC 9.4 不支持该写法
（`cannot be defaulted`）。clang 10 可行；libde265 用 gcc 无碍。

```bash
# libde265：只开解码器
cmake -S libde265-1.1.3 -B build-de265 -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX=$PREFIX \
  -DENABLE_SDL=OFF -DENABLE_ENCODER=OFF -DENABLE_DECODER=ON \
  -DENABLE_SHERLOCK265=OFF -DENABLE_INTERNAL_DEVELOPMENT_TOOLS=OFF \
  -DBUILD_SHARED_LIBS=ON -DBUILD_TESTING=OFF
cmake --build build-de265 -j"$(nproc)" && cmake --install build-de265

# libheif：libde265 走 pkg-config 找到；其余编解码器/示例/测试全关
export PKG_CONFIG_PATH=$PREFIX/lib/pkgconfig
CC=clang CXX=clang++ cmake -S libheif-1.23.2 -B build-heif -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=$PREFIX \
  -DCMAKE_PREFIX_PATH=$PREFIX -DCMAKE_INSTALL_RPATH='$ORIGIN' \
  -DWITH_LIBDE265=ON \
  -DWITH_X265=OFF -DWITH_KVAZAAR=OFF -DWITH_AOM_DECODER=OFF -DWITH_AOM_ENCODER=OFF \
  -DWITH_DAV1D=OFF -DWITH_JPEG_DECODER=OFF -DWITH_JPEG_ENCODER=OFF \
  -DWITH_FFMPEG_DECODER=OFF -DWITH_OPENJPH_DECODER=OFF -DWITH_OPENJPH_ENCODER=OFF \
  -DWITH_LIBSHARPYUV=OFF -DWITH_UNCOMPRESSED_CODEC=OFF -DWITH_WEBCODECS=OFF \
  -DWITH_EXAMPLES=OFF -DBUILD_TESTING=OFF -DBUILD_DOCUMENTATION=OFF \
  -DWITH_GDK_PIXBUF=OFF -DENABLE_PLUGIN_LOADING=OFF -DBUILD_SHARED_LIBS=ON
cmake --build build-heif -j"$(nproc)" && cmake --install build-heif

# heifshim.so：$ORIGIN 让它按 SONAME 找到同目录的 libheif.so.1
gcc -O2 -fPIC -shared -fvisibility=hidden -I "$PREFIX/include" \
  -o "$PREFIX/lib/libheifshim.so" heifshim.c \
  -L "$PREFIX/lib" -lheif -Wl,-rpath,'$ORIGIN' -Wl,--no-undefined

strip --strip-unneeded "$PREFIX/lib"/{libheif.so.1.23.2,libde265.so.0.2.3,libheifshim.so}
```

三个产物按 SONAME 命名后进 `linux/heic_so/`（约 2.8 MB）：

| 文件 | 来源 | 说明 |
| --- | --- | --- |
| `libheifshim.so` | 上面的 gcc 命令 | 只有 3 个平坦导出 |
| `libheif.so.1` | `build-heif/libheif/libheif.so.1.23.2` | RUNPATH `$ORIGIN` |
| `libde265.so.0` | `build-de265/libde265/libde265.so.0.2.3` | 由 libheif 的 DT_NEEDED 引用 |

文件名不能改：DT_NEEDED 写死的是带 SONAME 的名字。`linux/CMakeLists.txt` 把三者
一起装进 `${INSTALL_BUNDLE_LIB_DIR}`，Dart 侧从
`Platform.resolvedExecutable` 的兄弟目录 `lib/` 拼绝对路径 dlopen，取不到再退回
裸文件名（开发期 `flutter run` 用）。

## 依赖核对（dumpbin /DEPENDENTS 实测）

- `heif.dll`：`libde265.dll` + MSVCP140/VCRUNTIME140(_1) + UCRT（api-ms-win-crt-*，系统自带）。
- `libde265.dll`：仅 MSVC CRT + UCRT。
- `heifshim.dll`：仅 `heif.dll` + KERNEL32。
- 无 MinGW 运行时、无 x265/任何编码器依赖；解压即用，不依赖构建机 PATH。

Linux（readelf -d 实测）：

- `libheif.so.1`：`libde265.so.0` + libstdc++/libm/libgcc_s/libpthread/libc（发行版基础库）。
- `libde265.so.0`：libstdc++/libm/libgcc_s/libpthread/libc。
- `libheifshim.so`：仅 `libheif.so.1`，RUNPATH `$ORIGIN`。
- 三者都没有 x265 / 任何编码器依赖；与 Windows 一样解压即用。

## 许可

libheif 为 LGPL-3.0（部分子组件另有许可），libde265 为 LGPL-3.0，全文见
`windows/heic_dlls/licenses/`（`linux/heic_so/licenses/` 是同一份文件的副本，
Linux 打包按各自目录取），README 致谢已列条目。HEVC 码流专利为已知事项：
仅解码、开源非商用分发的实践风险低，若转为营利性分发需重新评估。
