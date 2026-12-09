import 'package:flutter_test/flutter_test.dart';
import 'package:apexduanju/app_state/update_channel_prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    updateChannelNotifier.value = UpdateChannel.stable;
  });

  test('默认通道是 stable', () {
    expect(updateChannelNotifier.value, UpdateChannel.stable);
  });

  test('saveUpdateChannel 更新 notifier 并落盘', () async {
    await saveUpdateChannel(UpdateChannel.prerelease);
    expect(updateChannelNotifier.value, UpdateChannel.prerelease);
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('update.channel.v1'), 'prerelease');
  });

  test('重启后 loadUpdateChannel 读回持久化值', () async {
    await saveUpdateChannel(UpdateChannel.prerelease);
    // 模拟重启：重置内存态后再加载。
    SharedPreferences.setMockInitialValues(<String, Object>{
      'update.channel.v1': 'prerelease',
    });
    updateChannelNotifier.value = UpdateChannel.stable;
    await loadUpdateChannel();
    expect(updateChannelNotifier.value, UpdateChannel.prerelease);
  });

  test('持久化了非法值时回落 stable', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'update.channel.v1': 'bogus',
    });
    await loadUpdateChannel();
    expect(updateChannelNotifier.value, UpdateChannel.stable);
  });
}
