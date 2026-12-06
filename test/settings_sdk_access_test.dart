import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:apexduanju/app_state/profile.dart';
import 'package:apexduanju/providers/data_providers.dart';
import 'package:apexduanju/screens/settings_screen.dart';
import 'package:apexduanju/theme/app_theme.dart';

/// SDK 调试入口的展示条件：昵称是「上玄」且该构建带 SDK 桥。
/// Linux 与其他平台同一套判据（早先按 Platform.isLinux 直接隐藏）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PackageInfo.setMockInitialValues(
      appName: 'ApexDrama',
      packageName: 'com.apexdrama.app',
      version: '1.8.0',
      buildNumber: '180',
      buildSignature: '',
    );
  });

  tearDown(() {
    profileNotifier.value = const UserProfile(nickname: '剧友', userId: '');
  });

  Future<void> pumpSettings(
    WidgetTester tester, {
    required bool sdkAvailable,
    required String nickname,
  }) async {
    profileNotifier.value = UserProfile(nickname: nickname, userId: '00000001');
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dataModeProvider.overrideWith(
            () => DataModeNotifier(sdkAvailable: sdkAvailable),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          home: const SettingsScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> runOnLinux(
    WidgetTester tester,
    Future<void> Function() body,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  testWidgets('Linux 上有 SDK 桥时，调试昵称能看到 SDK 调试入口', (WidgetTester tester) async {
    await runOnLinux(tester, () async {
      await pumpSettings(tester, sdkAvailable: true, nickname: '上玄');
      expect(find.text('SDK 调试'), findsOneWidget);
    });
  });

  testWidgets('没有 SDK 桥的构建即使昵称匹配也不显示调试入口', (WidgetTester tester) async {
    await runOnLinux(tester, () async {
      await pumpSettings(tester, sdkAvailable: false, nickname: '上玄');
      expect(find.text('SDK 调试'), findsNothing);
    });
  });

  testWidgets('昵称不匹配时仍隐藏调试入口', (WidgetTester tester) async {
    await runOnLinux(tester, () async {
      await pumpSettings(tester, sdkAvailable: true, nickname: '剧友');
      expect(find.text('SDK 调试'), findsNothing);
    });
  });
}
