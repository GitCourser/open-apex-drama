# 实施计划：单文件 MP4 剧集下载（第一期）

> 状态：代码已完成（分支 `feat/episode-download`，未提交）；analyze 零 issue、全量 439 测试通过。已全部真机（模拟器）验收：长按下载、解密落盘、飞行模式离线播放（含下载页冷启动入口）、展开/删除、下载页展示。待办：Windows 打包含 file_picker 产物验证。

## 目标

- 详情页 / 播放页可发起「下载本集」，下载已完成集可在下载页离线播放。
- 下载成品是**已解密的标准 MP4**，落盘后任何播放器都能直接放。
- 多平台目录规划 + 设置页自定义下载目录。
- 不接 WebDAV 同步、不做批量「下载整部」（本期不做，留扩展点）。

## 目录方案（已定稿）

默认位置（path_provider）：

| 平台 | 默认目录 | 说明 |
|---|---|---|
| Android | `<外部私有>/files/ApexDrama/downloads` | `getExternalStorageDirectory()`，免权限 |
| Windows | `视频\ApexDrama\downloads` | 桌面视频目录，可见易删 |
| macOS | `~/Movies/ApexDrama/downloads` | 同上 |

内部结构：

```
ApexDrama/downloads/
  └─ <dramaId>/
       ├─ meta.json        # 剧名、coverColorsSeed、集列表(id/标题/序号/时长)
       └─ <episodeId>.mp4  # 已解密成品；下载中为 <episodeId>.mp4.part
```

自定义目录：`app_state/download_prefs.dart`（cast_prefs 同构模板），key `download.custom_dir`，空 = 默认位置。切换目录不搬移旧内容；meta.json 记录实际落盘目录，下载页扫描多个「已知目录」的 dramaId 目录合并展示。

## 模块拆分（新文件均 ≤300 行）

### 1. `lib/download/download_paths.dart`（路径层）

- `Future<String> defaultDownloadRoot()`：按平台取默认目录，目录不存在则创建。
- `Future<String> resolveDownloadRoot()`：自定义目录优先，回退默认。
- `Future<List<String>> knownDownloadRoots()`：默认 + 自定义（存在才返回），供下载页扫描。

### 2. `lib/download/download_prefs.dart` → `lib/app_state/download_prefs.dart`（偏好）

- `cast_prefs.dart` 同构：`downloadCustomDirProviderNotifier` + `loadDownloadPrefs()`（main.dart `runApp` 前挂）+ `saveCustomDownloadDir(String)`。

### 3. `lib/services/download/download_media.dart`（选流，复用投屏判据）

- 从 `cast_media.dart` 抽出/复用「可下载流」判定：`hls||dash||url.isEmpty||加密但无 key` 排除。
- 清晰度挑选沿用 `pickCastStream` 的排序思路（默认取最高可用档；明文优先于加密不需要——成品都会解密，同档 H.264 优先保留）。
- 不强行复用 `CastMedia` 类型，产出 `DownloadMedia`（url/backupUrl/userAgent/contentKeyHex）。

### 4. `lib/services/download/download_task.dart`（下载引擎，核心）

流程：

1. `resolveForPlayback` 取址（复用 `SdkPlaybackRepository` 缓存，绝不重复解析）。
2. 选流；无可用流抛 `DownloadUnsupported`（UI 提示该集为 HLS，暂不支持）。
3. 拉 moov：`loadCencLayout`（cenc_media.dart），RangeFetcher 复用 `cast_proxy.dart` 的 `_rangeFetch` 思路（官方 UA + Range 回源；把该私有方法提为可复用，或新建 `lib/services/download/range_source.dart`）。
4. **明文流（无 key）**：直接流式 GET 写盘，逐块校验长度。
5. **加密流**：按样本分块下载 → 每块 `layout.apply(offset, data)` 解密 → 写盘。注意 `apply` 对 moov 区域有改写（encv→avc1 等），文件须整体按原偏移拼装；下载缓冲按样本边界对齐，避免跨样本块重复/遗漏解密。
6. 写 `.part`，全部完成后原子 rename 为 `.mp4`；中断残留 `.part` 在下载页扫描时清理（mtime 超过 24h 才删，防误删进行中任务）。
7. 进度回调：已下载字节 / 总字节（Content-Range 提供）。

依赖注入：`RangeFetcher` 与 HTTP 客户端参数化，测试注入本地假 CDN（照 `test/dlna/cast_proxy_test.dart` 的 loopback HttpServer 模式）。

### 5. `lib/services/download/download_store.dart`（本地索引）

- 每个根目录按 dramaId 扫描：读 `meta.json` + 枚举 `.mp4`。
- 内存态 `DownloadSnapshot`：`List<DownloadedDrama>`（含每集存在性、文件大小、完成时间）。SharedPreferences 存「下载任务清单」（进行中的 dramaId/episodeId + 断点 offset），防 App 被杀后任务丢失（本期先不做断点续传，被杀即重下，清单仅用于 UI 恢复状态）。

### 6. `lib/providers/download_providers.dart`（Riverpod 状态）

- `downloadStoreProvider`（FutureProvider，测试可 override 注入内存目录）。
- `DownloadController extends AsyncNotifier`：`enqueue(episode)` / `cancel(episodeId)` / `remove(episodeId)`；并发上限 2，队列 FIFO；进度经 `ValueNotifier<double>` 暴露给 UI（避免整树 rebuild）。
- 下载完成后 `ref.invalidate(downloadStoreProvider)`。

### 7. UI 改造

- `screens/downloads_screen.dart`：Mock 壳替换为真实列表（已下载 tab = dramaId 分组；下载中 tab = 队列 + 进度条 + 暂停/取消）。空态沿用 `EmptyState`。
- 详情页 / 播放页加下载入口按钮：已有下载集显示「已下载」，进行中显示进度。离线播放直接 `Video` 控件放本地 `file://`（播放器支持本地路径；验证点）。
- `settings_screen.dart`：下载设置组加「下载目录」条目（file_picker 选目录）+ 每集下载开关可后置。

### 8. 依赖

- `pubspec.yaml`：新增 `file_picker`（仅桌面/Android 选目录用；注意 Android 上 file_picker 选目录在部分机型需要 SAF，第一期 Android 允许隐藏该设置项——自定义目录仅桌面开放，Android 固定私有目录，规避 Scoped Storage）。

## 测试计划

- 单元：`download_media_test.dart`（选流排除 HLS/DASH）；`download_task_test.dart`（loopback 假 CDN：明文直下 / cenc 小 MP4 解密前后比对，复用 `test/dlna/cenc_test_support.dart`）；`.part` rename 原子性。
- Widget：`download_ui_test.dart`（下载页列表/进度、设置页目录条目），`ProviderScope(overrides:)` 注入假仓库 + 内存目录。
- 回归：`flutter analyze` 零 issue + `flutter test` 全绿 + `ui_layout_check_test.dart`。
- 真机验收（后置）：Android 模拟器下载加密集→断网→离线播放。

## 风险

- `CencLayout.apply` 是就地改写，样本边界对齐错误会产出坏文件——测试必须覆盖「分块下载 ≠ 单块下载」等价性。
- 桌面取「视频」目录在 Windows 上依赖 `path_provider` 的 known folder；若不可用回退 `文档\ApexDrama\downloads`。
- file_picker 新依赖在 Windows 的打包产物体积与 CI 兼容性需验证。
- 改动量预估 >400 行，按仓库规则走 PR。

## 实施顺序

1. download_prefs + download_paths（含 main.dart 挂载）
2. download_media 选流 + 单测
3. download_task 引擎 + 假 CDN 单测（cenc 小文件）
4. download_store + download_providers
5. UI：下载页 → 详情/播放页入口 → 设置页目录项
6. file_picker 依赖 + 平台差异收口
7. 全量验证 + PR（`Closes #<issue>`，若建 issue）
