import 'package:apexduanju/providers/data_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('使用模拟数据的平台不能切换到不可用的 SDK', () {
    final container = ProviderContainer.test(
      overrides: [
        dataModeProvider.overrideWith(
          () => DataModeNotifier(sdkAvailable: false),
        ),
      ],
    );
    final notifier = container.read(dataModeProvider.notifier);

    expect(container.read(dataModeProvider), DataMode.mock);
    notifier.set(DataMode.sdk);
    expect(container.read(dataModeProvider), DataMode.mock);
    notifier.toggle();
    expect(container.read(dataModeProvider), DataMode.mock);
  });

  test('SDK 可用时仍可从模拟数据切换回 SDK', () {
    final container = ProviderContainer.test(
      overrides: [
        dataModeProvider.overrideWith(
          () => DataModeNotifier(initialMode: DataMode.mock),
        ),
      ],
    );

    expect(container.read(dataModeProvider), DataMode.mock);
    container.read(dataModeProvider.notifier).toggle();
    expect(container.read(dataModeProvider), DataMode.sdk);
  });
}
