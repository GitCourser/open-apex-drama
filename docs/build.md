# 构建指南

## 环境要求

| 平台 | 要求 |
|---|---|
| 通用 | Flutter 稳定版（`sdk: ^3.13.7`，建议与上游 Flutter 发布节奏一致） |
| Android | Android SDK + 构建工具链（`flutter doctor` 全绿即可），运行需 Android 7.0+ |
| Windows | Visual Studio 2022「使用 C++ 的桌面开发」工作负载，运行需 Win10/11 x64 |
| Windows 打包 | 可选 Inno Setup 6（脚本在标准安装路径和 `../.tooling/InnoSetup6/` 下自动查找 ISCC，找不到时只出 zip 不出 setup.exe） |
| macOS | 完整 Xcode（只有命令行工具不够，`flutter build macos` 会直接报 `Xcode not installed`）+ Go 1.22 以上，运行需 macOS 13.0+ |
| Linux（实验性） | Flutter Linux 桌面工具链、GTK 3、libmpv，以及 Go 1.22 以上（构建期编 SDK 原生桥） |

构建配置已接入国内镜像（Gradle 腾讯源 + 阿里云 maven），见 `android/build.gradle.kts` 与 `android/settings.gradle.kts`。

## 常用命令

```bash
flutter pub get                       # 拉取依赖
flutter run                           # 调试运行
flutter analyze                       # 静态检查
flutter test                          # 单元测试
flutter build apk --release --split-per-abi  # Android：按 ABI 分包
flutter build windows --release       # Windows 产物（整目录）
powershell -ExecutionPolicy Bypass -File tool\package_windows.ps1
                                      # Windows 打包：便携版 zip + Inno Setup 安装器（产物在 dist/）
./tool/build_macos_sdk.sh             # macOS：Go SDK → universal 静态库（macos/Frameworks/）
./tool/package_macos.sh               # macOS 打包：编 SDK + 构建 + ad-hoc 签名 + zip（产物在 dist/）
```

## Linux 桌面开发

在 Ubuntu 24.04 或 Debian 12 上安装构建依赖和播放运行库（Go 在 PATH 里，或用 `GO=/path/to/go` 指定）：

```bash
sudo apt-get install clang cmake ninja-build pkg-config libgtk-3-dev libstdc++-12-dev libmpv-dev libepoxy-dev
flutter pub get
flutter run -d linux
flutter build linux --release
```

可执行文件和运行资源位于 `build/linux/<架构>/release/bundle/`。Linux 与其余平台一样走 SDK
直连：`openhongguo` 插件的 `linux/` 实现在构建期用 Go 把 SDK 核心编成
`libopenhongguo.so`，再随插件拷进 bundle（源码目录只读，编译产物落在 CMake binary dir）。
首次构建会多花一两分钟编 Go 核心；`--dart-define=USE_MOCK=true` 仍可启动纯演示数据版，
`--dart-define=LINUX_SDK_BRIDGE=false` 则用于不含原生桥的裁剪构建。

发版由 CI 在 `ubuntu-24.04` 上构建，把 `build/linux/x64/release/bundle/` 打成
`ApexDrama-<版本>-linux-x64.tar.gz`（解压得到 `bundle/`）；包内不含 libmpv，运行需系统安装，
glibc 需 2.39 以上。

Linux 实验版的观看历史和收藏保存在本机，WebDAV 云同步显示「敬请期待」。应用内更新在 Linux 保持禁用，只提供网页下载。

封面是 HEIC 时 Linux 引擎解不了（`Invalid image data`），与 Windows 一样由随包的
`linux/heic_so/`（libheif + libde265 + shim）在应用内解码兜底；构建命令与产物核对见
`tool/build_heic_dlls.md`。三个 `.so` 由 `linux/CMakeLists.txt` 装进 `bundle/lib/`，Dart 侧按
`Platform.resolvedExecutable` 的 `lib/` 兄弟目录加载。

在 VNC 等软件 OpenGL 会话中，显式设置 `LIBGL_ALWAYS_SOFTWARE=1` 会让启动器使用 Skia 渲染。Debian 12 + TigerVNC 已验证此配置下视频帧可以正常刷新。

```bash
LIBGL_ALWAYS_SOFTWARE=1 flutter run -d linux

# 从构建出的 bundle 启动（以 x64 为例）
cd build/linux/x64/release/bundle
LIBGL_ALWAYS_SOFTWARE=1 ./apexduanju
```

## 版本号

```
pubspec.yaml: version: <major>.<minor>.<patch>+<buildNumber>
buildNumber = major*100 + minor*10 + patch      # 1.4.0 -> 140
```

- patch 固定一位数（0–9），满 9 自动进位到 minor（`1.1.9 -> 1.2.0`）
- 用脚本自增，不要手改：

```bash
powershell -ExecutionPolicy Bypass -File tool\bump_version.ps1          # patch+1
powershell -ExecutionPolicy Bypass -File tool\bump_version.ps1 -Version 1.2.0
```

## Android 签名（可选）

本地 release 构建默认使用 debug 签名，可直接安装测试。若需要正式签名：

1. 生成你自己的 keystore（**不要提交到仓库**，`.gitignore` 已拦截 `*.jks` / `*.keystore` / `key.properties`）：

   ```bash
   keytool -genkey -v -keystore <你的签名>.jks -keyalg RSA -keysize 2048 -validity 36500 -alias <别名>
   ```

2. 在 `android/` 下创建 `key.properties`（路径含中文时 Gradle 已按 UTF-8 读取）：

   ```properties
   storeFile=<keystore 绝对路径>
   storePassword=<store 密码>
   keyAlias=<别名>
   keyPassword=<key 密码>
   ```

   存在该文件时 release 构建自动切换正式签名；删除即回退 debug。

3. 校验签名：

   ```bash
   apksigner verify --print-certs build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
   ```

## 产物命名约定

`update_service` 按文件名筛选 Release 资产（应用内检查更新），命名必须包含：

| 平台 | 文件名 |
|---|---|
| Android arm64 | `ApexDrama-v<版本>-arm64-v8a.apk` |
| Android armv7 | `ApexDrama-v<版本>-armeabi-v7a.apk` |
| Windows 安装器 | `ApexDrama-<版本>-windows-x64-setup.exe` |
| Windows 便携版 | `ApexDrama-<版本>-windows-x64.zip` |
| macOS 通用包 | `ApexDrama-<版本>-macos-universal.zip` |

APK 带 `v` 前缀，Windows 与 macOS 包不带。

## macOS 分发

走免费分发：`tool/package_macos.sh` 只做 **ad-hoc 签名**（`codesign -s -`），
没有 Developer ID 证书，也不做 Apple 公证。代价和对应做法：

- 用户首次打开一定被 Gatekeeper 拦下（「无法验证开发者」或「已损坏」）。
  发布说明与 zip 内的使用说明都写了这条命令，清掉隔离标记即可：

  ```bash
  xattr -dr com.apple.quarantine /Applications/ApexDrama.app
  ```

- macOS 15 起 Finder 右键「打开」不再能绕过，上面这条命令或
  「系统设置 → 隐私与安全性 → 仍要打开」是仅有的两条路。

- 应用内更新在 macOS 上只给「网页下载」：包是 zip，替换正在运行的 `.app`
  需要先杀掉自己再起辅助进程，不划算。`UpdatePrompt` 按 `Platform.isMacOS`
  隐藏「直连下载」按钮，`update_service` 按资产名里的 `macos` 挑选 zip。

## macOS 的 SDK 接入方式

SDK fork 的 Flutter 包的 `flutter.plugin.platforms` 只有 android / ios /
windows，没有 macos，所以 **macOS 不走插件**，改由 Runner 自己实现同名
MethodChannel：

```
Dart (package:openhongguo)
  └─ MethodChannel 'dev.openhongguo/flutter'
       └─ macos/Runner/OpenhongguoPlugin.swift   ← Runner 内实现
            └─ libopenhongguo.a（Go c-archive，universal）
```

- `tool/build_macos_sdk.sh` 用 SDK 的 `bindings/windowspoc/main.go`（纯 Go +
  标准库 cgo，导出 5 个 `OHG*` 函数）编 `darwin/amd64` 与 `darwin/arm64`，
  `lipo` 合成 `macos/Frameworks/libopenhongguo.a`。与 Windows 的
  `openhongguo.dll` 是同一份源码，不改 SDK。
- Swift 侧用 `macos/Runner/OpenhongguoBridge.h` 作桥接头，
  `OHGCall` 丢到并发队列（同步调用最长可阻塞 5 分钟），结果回主线程。
- **Go 1.27 的最小 macOS 版本是 13.0**（`cmd/link` 里写死），所以
  `MACOSX_DEPLOYMENT_TARGET` 提到 13.0；`media_kit_libs_macos_video`
  要求 12.0，两者取高。
- 沙盒关闭（`Release.entitlements` 里 `app-sandbox = false`）：沙盒下写
  `~/Downloads`、用 `Process` 拉起系统程序都会被拦，而本项目不上架
  Mac App Store。同时补了 `com.apple.security.network.client`——Flutter
  macOS 模板的 Release 配置默认没有这条，漏了会让 release 包的每个请求
  都失败。

静态库约 18 MB，`.gitignore` 已排除 `macos/Frameworks/`，构建时现编。

## SDK 说明

项目通过 **git 依赖**引用水果平台短剧的非官方 SDK（Apache-2.0），指向自维护的 fork
[Sxuan-Coder/openhongguo](https://github.com/Sxuan-Coder/openhongguo)（`ref` 锁定 commit），
上游项目见 README 致谢：

- Android / iOS：预编译原生库（core.jar / libgojni.so / xcframework）随 git 依赖分发，
  `pub get` 后即可构建运行，含最新播放协议修复
- Windows：fork 内含 cgo DLL 桥接与预编译 openhongguo.dll，源码构建完整可用；
  桥接的构建说明见 fork 仓库 `bindings/flutter/windows/BUILD_DLL.md`
- Linux：fork 内含 `bindings/flutter/linux` 插件实现（C++ MethodChannel 桥），构建期用
  Go 1.22 以上把 SDK 核心编成 `libopenhongguo.so`，只支持 x86_64（构建时校验）
- macOS：不走插件，由 Runner 自己实现同名通道（见上文「macOS 的 SDK 接入方式」）
- 升级 SDK：在 fork 同步上游最新代码（或合入所需上游 PR）后，手动更新 `pubspec.yaml` 中该依赖的 `ref`
- **重建 Android 原生库必须用 Go 1.26.3 及以上**：Go 1.26.0/1.26.1 在 32 位
  Android 8.0–10（API 26–29）上会调用被 seccomp 拦截的 `futex_time64`，进程收到
  SIGSYS 直接闪退（[golang/go#77621](https://github.com/golang/go/issues/77621)）。
  上游 v0.4.0 的 `natives.tgz` 仍是 Go 1.26.0 构建，直接取用会复现该问题；重编后
  在 fork 提交并更新 `ref`（见 [issue #15](https://github.com/Sxuan-Coder/open-apex-drama/issues/15)）
