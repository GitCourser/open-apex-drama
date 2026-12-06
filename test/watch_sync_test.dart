import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:apexduanju/data/local/watch_store.dart';
import 'package:apexduanju/providers/sync_providers.dart';
import 'package:apexduanju/providers/watch_providers.dart';
import 'package:apexduanju/services/watch_sync_document.dart';
import 'package:apexduanju/services/watch_sync_service.dart';
import 'package:apexduanju/services/webdav_client.dart';
import 'package:apexduanju/services/webdav_sync_settings.dart';

WatchSnapshot _entry(
  String id, {
  int episode = 1,
  int progress = 0,
  int at = 0,
}) {
  return WatchSnapshot(
    seriesId: id,
    title: '剧$id',
    category: '都市',
    kind: '短剧',
    episodes: 80,
    coverUrl: '',
    coverColorsSeed: 'seed-$id',
    lastEpisodeNumber: episode,
    lastEpisodeTitle: '第$episode集',
    progressSeconds: progress,
    durationSeconds: 120,
    lastWatchAt: at,
  );
}

SyncDocument _doc({
  List<WatchSnapshot> history = const <WatchSnapshot>[],
  List<WatchSnapshot> favorites = const <WatchSnapshot>[],
  Map<String, int> deletedHistory = const <String, int>{},
  Map<String, int> deletedFavorites = const <String, int>{},
}) {
  return SyncDocument(
    history: history,
    favorites: favorites,
    deletedHistory: deletedHistory,
    deletedFavorites: deletedFavorites,
  );
}

/// 内存版 WebDAV：只模拟同步文件本身。
class _FakeWebDavClient extends WebDavClient {
  _FakeWebDavClient()
    : super(
        config: const WebDavConfig(
          serverUrl: WebDavConfig.defaultServerUrl,
          username: 'u',
          password: 'p',
        ),
      );

  String? content;
  int uploadCount = 0;

  /// 云端当前的强 ETag；null 表示服务端不给。
  String? etag;

  /// 接下来几次上传返回 412（模拟另一台设备抢先写入）。
  int pendingConflicts = 0;

  /// 412 发生时模拟「那台设备已经写进了新内容」。
  void Function()? onConflict;

  /// 上传耗时期间本机继续写入的模拟钩子。
  Future<void> Function()? duringUpload;

  @override
  Future<WebDavFile> downloadFile() async => (content: content, etag: etag);

  @override
  Future<String?> download() async => content;

  @override
  Future<void> upload(String content, {WebDavFile? basedOn}) async {
    if (pendingConflicts > 0) {
      pendingConflicts--;
      onConflict?.call();
      throw const WebDavException('版本冲突', statusCode: 412);
    }
    await duringUpload?.call();
    this.content = content;
    uploadCount++;
    etag = '"v$uploadCount"';
  }

  @override
  Future<void> ensureDirectory() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Linux 的模拟数据不会启用 WebDAV 同步', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      SharedPreferences.setMockInitialValues(<String, Object>{
        WebDavSyncSettings.serverKey: 'http://127.0.0.1:1/',
        WebDavSyncSettings.usernameKey: 'user',
        WebDavSyncSettings.passwordKey: 'password',
        WebDavSyncSettings.modeKey: SyncMode.onChange.name,
      });
      int storeReads = 0;
      final container = ProviderContainer.test(
        overrides: [
          watchStoreProvider.overrideWith((ref) async {
            storeReads++;
            return WatchStore.load();
          }),
        ],
      );
      final state = await container.read(webDavSyncProvider.future);
      final sync = container.read(webDavSyncProvider.notifier);
      sync.checkAutoSync();
      expect(state.isConfigured, isFalse);
      expect(await sync.syncNow(), '敬请期待');
      expect(await sync.syncNow(manual: false), '敬请期待');
      await expectLater(
        sync.testConnection(
          const WebDavConfig(
            serverUrl: 'http://127.0.0.1:1/',
            username: 'user',
            password: 'password',
          ),
        ),
        throwsA(isA<WebDavException>().having((e) => e.message, 'message', '敬请期待')),
      );
      expect(storeReads, 0);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(WebDavSyncSettings.usernameKey), 'user');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('mergeSyncDocuments', () {
    // 墓碑保留 180 天，测试时间戳必须贴近当前时间，否则会被当作过期墓碑清掉。
    final int base = DateTime.now().millisecondsSinceEpoch;

    test('same series keeps the newer progress', () {
      final SyncDocument merged = mergeSyncDocuments(
        _doc(
          history: <WatchSnapshot>[
            _entry('a', episode: 3, progress: 30, at: base - 1000),
          ],
        ),
        _doc(
          history: <WatchSnapshot>[
            _entry('a', episode: 8, progress: 88, at: base),
          ],
        ),
      );
      expect(merged.history.single.lastEpisodeNumber, 8);
      expect(merged.history.single.progressSeconds, 88);
    });

    test('起播占位不会把另一台设备的同集进度冲成 0', () {
      // local 是刚起播的那台（progress=0 但时间更新），remote 是看到一半的那台。
      final SyncDocument merged = mergeSyncDocuments(
        _doc(
          history: <WatchSnapshot>[
            _entry('a', episode: 5, progress: 0, at: base),
          ],
        ),
        _doc(
          history: <WatchSnapshot>[
            _entry('a', episode: 5, progress: 90, at: base - 1000),
          ],
        ),
      );
      expect(merged.history.single.lastEpisodeNumber, 5);
      expect(merged.history.single.progressSeconds, 90);
      expect(merged.history.single.lastWatchAt, base);
    });

    test('跨集仍以较新的记录为准，不被合并规则拖住', () {
      final SyncDocument merged = mergeSyncDocuments(
        _doc(
          history: <WatchSnapshot>[
            _entry('a', episode: 6, progress: 0, at: base),
          ],
        ),
        _doc(
          history: <WatchSnapshot>[
            _entry('a', episode: 5, progress: 90, at: base - 1000),
          ],
        ),
      );
      expect(merged.history.single.lastEpisodeNumber, 6);
      expect(merged.history.single.progressSeconds, 0);
    });

    test('tombstone newer than the record removes it', () {
      final SyncDocument merged = mergeSyncDocuments(
        _doc(history: <WatchSnapshot>[_entry('a', at: base - 1000)]),
        _doc(deletedHistory: <String, int>{'a': base}),
      );
      expect(merged.history, isEmpty);
      expect(merged.deletedHistory['a'], base);
    });

    test('watching again after deletion revives the record', () {
      final SyncDocument merged = mergeSyncDocuments(
        _doc(
          history: <WatchSnapshot>[_entry('a', episode: 5, at: base)],
          deletedHistory: <String, int>{'a': base - 1000},
        ),
        _doc(deletedHistory: <String, int>{'a': base - 1000}),
      );
      expect(merged.history.single.lastEpisodeNumber, 5);
      expect(merged.deletedHistory.containsKey('a'), isFalse);
    });

    test('favorite deletion propagates, local favorite kept otherwise', () {
      final SyncDocument merged = mergeSyncDocuments(
        _doc(favorites: <WatchSnapshot>[_entry('keep', at: base - 1000)]),
        _doc(
          favorites: <WatchSnapshot>[
            _entry('keep', at: base - 2000),
            _entry('gone', at: base - 3000),
          ],
          deletedFavorites: <String, int>{'gone': base - 1500},
        ),
      );
      expect(merged.favorites.map((WatchSnapshot e) => e.seriesId), <String>[
        'keep',
      ]);
    });

    test('history is capped at the store limit', () {
      final List<WatchSnapshot> many = <WatchSnapshot>[
        for (int i = 0; i < WatchStore.historyLimit + 5; i++)
          _entry('id$i', at: base + i),
      ];
      final SyncDocument merged = mergeSyncDocuments(
        _doc(history: many),
        SyncDocument.empty(),
      );
      expect(merged.history, hasLength(WatchStore.historyLimit));
      expect(merged.history.first.seriesId, 'id${WatchStore.historyLimit + 4}');
    });
  });

  group('SyncDocument json', () {
    test('round trips entries and tombstones', () {
      final SyncDocument source = _doc(
        history: <WatchSnapshot>[_entry('a', episode: 2, progress: 20, at: 10)],
        favorites: <WatchSnapshot>[_entry('b', at: 20)],
        deletedHistory: <String, int>{'c': 30},
        deletedFavorites: <String, int>{'d': 40},
      );
      final SyncDocument decoded = SyncDocument.fromJsonString(
        source.toJsonString(),
      );
      expect(decoded.contentSignature(), source.contentSignature());
    });

    test('rejects non-object json so sync can abort safely', () {
      expect(
        () => SyncDocument.fromJsonString('[]'),
        throwsA(isA<FormatException>()),
      );
    });

    test('skips invalid entries instead of failing the whole file', () {
      final SyncDocument decoded = SyncDocument.fromJsonString(
        '{"history":[{"seriesId":42},{"seriesId":"ok","lastWatchAt":5}]}',
      );
      expect(decoded.history.single.seriesId, 'ok');
    });
  });

  group('WatchStore tombstones', () {
    test('removeFavorite persists a tombstone across reload', () async {
      final WatchStore store = await WatchStore.load();
      await store.toggleFavorite(_entry('a', at: 10));
      await store.removeFavorite('a');

      final WatchStore reloaded = await WatchStore.load();
      expect(reloaded.favorites(), isEmpty);
      expect(reloaded.deletedFavorites().containsKey('a'), isTrue);
    });

    test('clearHistory tombstones every entry', () async {
      final WatchStore store = await WatchStore.load();
      await store.upsertHistory(_entry('a', at: 1));
      await store.upsertHistory(_entry('b', at: 2));
      await store.clearHistory();

      final WatchStore reloaded = await WatchStore.load();
      expect(reloaded.history(), isEmpty);
      expect(reloaded.deletedHistory().keys.toSet(), <String>{'a', 'b'});
    });

    test('re-watching removes the stale tombstone', () async {
      final WatchStore store = await WatchStore.load();
      await store.upsertHistory(_entry('a', at: 10));
      await store.removeHistory('a');
      await store.upsertHistory(_entry('a', at: 20));
      expect(store.deletedHistory().containsKey('a'), isFalse);
    });
  });

  group('WatchSyncService', () {
    test('first sync uploads local data, second device pulls it', () async {
      final _FakeWebDavClient client = _FakeWebDavClient();

      final WatchStore phone = WatchStore.inMemory(
        history: <WatchSnapshot>[
          _entry('a', episode: 4, progress: 44, at: 100),
        ],
        favorites: <WatchSnapshot>[_entry('b', at: 90)],
      );
      final WatchSyncResult first = await WatchSyncService(
        config: client.config,
        client: client,
      ).sync(phone);
      expect(first.uploaded, isTrue);
      expect(client.uploadCount, 1);

      final WatchStore desktop = WatchStore.inMemory();
      final WatchSyncResult second = await WatchSyncService(
        config: client.config,
        client: client,
      ).sync(desktop);
      expect(second.pulledRecords, 2);
      expect(desktop.history().single.lastEpisodeNumber, 4);
      expect(desktop.favorites().single.seriesId, 'b');
      // 拉取后内容与云端一致，不重复上传。
      expect(client.uploadCount, 1);
    });

    test('deletion on one device removes the record on the other', () async {
      final _FakeWebDavClient client = _FakeWebDavClient();
      final WatchStore phone = WatchStore.inMemory(
        history: <WatchSnapshot>[_entry('a', at: 100)],
      );
      final WatchStore desktop = WatchStore.inMemory(
        history: <WatchSnapshot>[_entry('a', at: 100)],
      );
      await WatchSyncService(config: client.config, client: client).sync(phone);

      await phone.removeHistory('a');
      await WatchSyncService(config: client.config, client: client).sync(phone);
      await WatchSyncService(
        config: client.config,
        client: client,
      ).sync(desktop);

      expect(phone.history(), isEmpty);
      expect(desktop.history(), isEmpty);
    });

    test('起播占位同步后不会把另一台设备上看到一半的进度冲掉', () async {
      final _FakeWebDavClient client = _FakeWebDavClient();
      final int now = DateTime.now().millisecondsSinceEpoch;

      // 手机：看到第 5 集 90%。
      final WatchStore phone = WatchStore.inMemory(
        history: <WatchSnapshot>[
          _entry('a', episode: 5, progress: 90, at: now - 2000),
        ],
      );
      await WatchSyncService(config: client.config, client: client).sync(phone);

      // 桌面：打开同一集，起播瞬间写入 progress=0 的占位记录。
      final WatchStore desktop = WatchStore.inMemory(
        history: <WatchSnapshot>[_entry('a', episode: 5, progress: 0, at: now)],
      );
      await WatchSyncService(
        config: client.config,
        client: client,
      ).sync(desktop);
      expect(desktop.history().single.progressSeconds, 90);

      // 手机再同步一次，也不能被云端的 0 反噬。
      await WatchSyncService(config: client.config, client: client).sync(phone);
      expect(phone.history().single.progressSeconds, 90);
      expect(phone.history().single.lastEpisodeNumber, 5);
    });

    test('corrupt remote file aborts instead of overwriting', () async {
      final _FakeWebDavClient client = _FakeWebDavClient()
        ..content = '{ this is not json';
      final WatchStore store = WatchStore.inMemory(
        history: <WatchSnapshot>[_entry('a', at: 100)],
      );
      await expectLater(
        WatchSyncService(config: client.config, client: client).sync(store),
        throwsA(isA<WatchSyncFormatException>()),
      );
      expect(client.uploadCount, 0);
      expect(store.history(), hasLength(1));
    });

    test('localOverwrite replaces the cloud file with local data', () async {
      final _FakeWebDavClient client = _FakeWebDavClient()
        ..content = _doc(
          history: <WatchSnapshot>[_entry('remote-only', at: 200)],
          favorites: <WatchSnapshot>[_entry('remote-fav', at: 200)],
        ).toJsonString();
      final WatchStore store = WatchStore.inMemory(
        history: <WatchSnapshot>[_entry('local', at: 100)],
      );

      final WatchSyncResult result = await WatchSyncService(
        config: client.config,
        strategy: SyncStrategy.localOverwrite,
        client: client,
      ).sync(store);

      expect(result.uploaded, isTrue);
      expect(result.pulledRecords, 0);
      final SyncDocument remote = SyncDocument.fromJsonString(client.content!);
      expect(remote.history.map((WatchSnapshot e) => e.seriesId), <String>[
        'local',
      ]);
      expect(remote.favorites, isEmpty);
      // 本地数据不被云端内容改写。
      expect(store.history().single.seriesId, 'local');
    });

    test('localOverwrite skips upload when cloud already matches', () async {
      final _FakeWebDavClient client = _FakeWebDavClient();
      final WatchStore store = WatchStore.inMemory(
        history: <WatchSnapshot>[_entry('a', at: 100)],
      );
      final WatchSyncService service = WatchSyncService(
        config: client.config,
        strategy: SyncStrategy.localOverwrite,
        client: client,
      );

      await service.sync(store);
      await service.sync(store);
      expect(client.uploadCount, 1);
    });

    test('另一个设备抢先写入（412）时重新合并，不覆盖它的记录', () async {
      final _FakeWebDavClient client = _FakeWebDavClient()
        ..content = _doc(history: <WatchSnapshot>[_entry('phone', at: 200)])
            .toJsonString()
        ..etag = '"e1"'
        ..pendingConflicts = 1;
      client.onConflict = () {
        // 抢写的那台设备又写了一条记录，云端版本随之前进。
        final SyncDocument cloud = SyncDocument.fromJsonString(client.content!);
        client.content = _doc(
          history: <WatchSnapshot>[...cloud.history, _entry('other', at: 300)],
        ).toJsonString();
        client.etag = '"e2"';
      };

      final WatchStore desktop = WatchStore.inMemory(
        history: <WatchSnapshot>[_entry('desktop', at: 100)],
      );
      final WatchSyncResult result = await WatchSyncService(
        config: client.config,
        client: client,
      ).sync(desktop);

      expect(result.uploaded, isTrue);
      expect(
        desktop.history().map((WatchSnapshot e) => e.seriesId).toSet(),
        <String>{'desktop', 'phone', 'other'},
      );
      // 对端记录也留在云端，没有被本机覆盖掉。
      final SyncDocument cloud = SyncDocument.fromJsonString(client.content!);
      expect(
        cloud.history.map((WatchSnapshot e) => e.seriesId).toSet(),
        <String>{'desktop', 'phone', 'other'},
      );
    });

    test('冲突超过重试上限时把错误交给上层', () async {
      final _FakeWebDavClient client = _FakeWebDavClient()
        ..content = _doc(history: <WatchSnapshot>[_entry('phone', at: 200)])
            .toJsonString()
        ..etag = '"e1"'
        ..pendingConflicts = 5;
      final WatchStore store = WatchStore.inMemory(
        history: <WatchSnapshot>[_entry('desktop', at: 100)],
      );

      await expectLater(
        WatchSyncService(config: client.config, client: client).sync(store),
        throwsA(
          isA<WebDavException>().having(
            (WebDavException e) => e.statusCode,
            'statusCode',
            412,
          ),
        ),
      );
      expect(client.uploadCount, 0);
    });

    test('上传期间新写入的进度不会被打回上传前的旧值', () async {
      final _FakeWebDavClient client = _FakeWebDavClient();
      final WatchStore store = WatchStore.inMemory(
        history: <WatchSnapshot>[
          _entry('a', episode: 1, progress: 10, at: 100),
        ],
      );
      client.duringUpload = () async {
        await store.upsertHistory(
          _entry('a', episode: 3, progress: 66, at: 500),
        );
      };

      await WatchSyncService(config: client.config, client: client).sync(store);

      expect(store.history().single.lastEpisodeNumber, 3);
      expect(store.history().single.progressSeconds, 66);
    });
  });

  group('WebDavSyncSettings', () {
    test('migrates the legacy default remote dir', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        WebDavSyncSettings.remoteDirKey: WebDavConfig.legacyDefaultRemoteDir,
      });
      final WebDavSyncSettings settings = await WebDavSyncSettings.load();
      expect(settings.config.remoteDir, WebDavConfig.defaultRemoteDir);
      expect(WebDavConfig.defaultRemoteDir, 'ApexDrama');
    });

    test('keeps a custom remote dir untouched', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        WebDavSyncSettings.remoteDirKey: 'my/dramas',
      });
      final WebDavSyncSettings settings = await WebDavSyncSettings.load();
      expect(settings.config.remoteDir, 'my/dramas');
    });

    test('strategy defaults to merge and survives a save', () async {
      final WebDavSyncSettings initial = await WebDavSyncSettings.load();
      expect(initial.strategy, SyncStrategy.merge);

      await initial.copyWith(strategy: SyncStrategy.localOverwrite).save();
      final WebDavSyncSettings reloaded = await WebDavSyncSettings.load();
      expect(reloaded.strategy, SyncStrategy.localOverwrite);
    });
  });
}
