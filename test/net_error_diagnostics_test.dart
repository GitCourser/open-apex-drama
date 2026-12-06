import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openhongguo/openhongguo.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:apexduanju/data/remote/openhongguo_service.dart';
import 'package:apexduanju/data/repository/repositories.dart';
import 'package:apexduanju/data/repository/sdk_repositories.dart';
import 'package:apexduanju/models/catalog.dart';
import 'package:apexduanju/models/drama.dart';
import 'package:apexduanju/providers/data_providers.dart';
import 'package:apexduanju/services/diagnostic_log.dart';
import 'package:apexduanju/services/net_diagnostics.dart';
import 'package:apexduanju/services/runtime_config.dart';
import 'package:apexduanju/services/webdav_client.dart';
import 'package:apexduanju/services/watch_sync_service.dart';

/// 只实现仓库会调到的方法，其余经 noSuchMethod 兜底。
class _FakeClient implements OpenhongguoClient {
  bool episodesFail = false;

  @override
  Future<PagedResult<Episode>> listEpisodes(
    String seriesId, [
    EpisodeOptions options = const EpisodeOptions(),
  ]) async {
    if (episodesFail) {
      throw OpenhongguoException(
        ErrorCode.transport,
        '网络抖动',
        retryable: true,
      );
    }
    return PagedResult<Episode>(
      items: <Episode>[
        Episode(id: '$seriesId-ep1', number: 1),
      ],
      cursor: '',
      hasMore: false,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _FakeService implements OpenhongguoService {
  _FakeService(this._client);

  final _FakeClient _client;

  @override
  Future<OpenhongguoClient> client() async => _client;

  @override
  Future<void> resetDevice() async {}

  @override
  Future<void> release() async {}
}

class _ThrowingRepo implements CatalogRepository {
  @override
  Future<DramaPage> discoverFeed(String channelLabel, {String cursor = ''}) {
    throw const ApiException(
      code: 'TRANSPORT',
      message: 'transport failure',
      retryable: true,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _EmptyRepo implements CatalogRepository {
  @override
  Future<DramaPage> discoverFeed(String channelLabel, {String cursor = ''}) {
    return Future<DramaPage>.value(
      const DramaPage(items: <Drama>[], cursor: '', hasMore: false),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

Future<String> _report() => DiagnosticLog.instance.buildReport(
      appVersion: 'test',
      platform: 'test',
      osVersion: 'test',
    );

const MethodChannel _pathProviderChannel = MethodChannel(
  'plugins.flutter.io/path_provider',
);

void main() {
  late Directory directory;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    directory = await Directory.systemTemp.createTemp('net_diag_test');
    // 单例的缓存目录指向临时目录，flush / 报告在测试里真实可跑。
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, (
      MethodCall call,
    ) async => directory.path);
  });

  tearDown(() async {
    await DiagnosticLog.instance.flush();
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    await directory.delete(recursive: true);
  });

  test('ApiException 错误码映射为日志枚举', () {
    expect(netErrorKindFromApiCode('TRANSPORT'), NetErrorKind.transport);
    expect(
      netErrorKindFromApiCode('ANONYMOUS_LIMITED'),
      NetErrorKind.anonymousLimited,
    );
    expect(netErrorKindFromApiCode('DEVICE_REJECTED'), NetErrorKind.deviceRejected);
    expect(netErrorKindFromApiCode('SIGNER_UNAVAILABLE'), NetErrorKind.signerUnavailable);
    expect(netErrorKindFromApiCode('SOMETHING_NEW'), NetErrorKind.unknown);
  });

  test('不同异常类型映射为对应日志字段', () async {
    recordNetError(
      op: NetOp.sync,
      error: const WebDavException('拒绝访问', statusCode: 401),
    );
    recordNetError(
      op: NetOp.sync,
      error: const WatchSyncFormatException('文档无法解析'),
    );
    recordNetError(
      op: NetOp.resolve,
      error: const ApiException(
        code: 'RATE_LIMITED',
        message: '',
        retryable: true,
      ),
    );
    final String report = await _report();
    expect(
      report,
      contains('net_error op=sync kind=webdav retryable=true status=401'),
    );
    expect(report, contains('net_error op=sync kind=format retryable=false'));
    expect(
      report,
      contains('net_error op=resolve kind=rateLimited retryable=true'),
    );
  });

  test('SDK 仓库失败时记录操作与错误码', () async {
    final _FakeClient client = _FakeClient()..episodesFail = true;
    final SdkPlaybackRepository repo = SdkPlaybackRepository(
      service: _FakeService(client),
      resolveBackoff: const <Duration>[],
    );
    await expectLater(repo.episodes('s1'), throwsA(isA<ApiException>()));
    final String report = await _report();
    expect(
      report,
      contains('net_error op=episodes kind=transport retryable=true'),
    );
  });

  test('首页 feed 失败降级时记录 feed_fallback', () async {
    final ProviderContainer container = ProviderContainer(
      overrides: [catalogRepositoryProvider.overrideWithValue(_ThrowingRepo())],
    );
    addTearDown(container.dispose);
    final HomeFeed feed = await container.read(
      homeFeedProvider(const HomeFeedKey('推荐')).future,
    );
    expect(feed.isFallback, isTrue);
    final String report = await _report();
    expect(report, contains('feed_fallback kind=transport'));
  });

  test('首页 feed 空列表降级记 kind=empty', () async {
    final ProviderContainer container = ProviderContainer(
      overrides: [catalogRepositoryProvider.overrideWithValue(_EmptyRepo())],
    );
    addTearDown(container.dispose);
    final HomeFeed feed = await container.read(
      homeFeedProvider(const HomeFeedKey('推荐')).future,
    );
    expect(feed.isFallback, isTrue);
    final String report = await _report();
    expect(report, contains('feed_fallback kind=empty'));
  });

  test('runtime.json 拉取失败记 ok=false', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await RuntimeConfig.refreshNow(fetch: (Uri uri) async => null);
    final String report = await _report();
    expect(report, contains('runtime_config ok=false'));
  });

  test('runtime.json 拉取成功记 ok=true', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await RuntimeConfig.refreshNow(
      fetch: (Uri uri) async => '{"signer":{"url":"https://sig.example"}}',
    );
    final String report = await _report();
    expect(report, contains('runtime_config ok=true'));
  });
}
