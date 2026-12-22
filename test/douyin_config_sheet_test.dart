// 抖音商城配置与单号导入面板 Widget 测试（全合成样本）
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pickup_app/core/models/package.dart';
import 'package:pickup_app/platform/connectors/connector_manager.dart';
import 'package:pickup_app/platform/connectors/platform_connector.dart';
import 'package:pickup_app/platform/storage/douyin_capture_store.dart';
import 'package:pickup_app/ui/providers/package_provider.dart';
import 'package:pickup_app/ui/screens/douyin/douyin_config_sheet.dart';

class _MemPackageList extends PackageListNotifier {
  _MemPackageList() {
    state = const [];
  }
}

class _NoopConnectorManager extends ConnectorManager {
  _NoopConnectorManager(super.ref);

  @override
  Future<int> syncWithConnectors(
    List<PlatformConnector> connectors, {
    void Function()? onEarlyProgress,
    bool force = false,
    bool forceSignedDetail = false,
    Duration? perPlatformTimeout,
  }) async =>
      0;
}

void main() {
  setUp(() {
    DouyinCaptureStore.resetMemoryFallback();
  });

  testWidgets('手动输入合成运单号并提交后，写入 platform=douyin 包裹', (tester) async {
    late _MemPackageList listNotifier;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          packageListProvider.overrideWith((ref) {
            listNotifier = _MemPackageList();
            return listNotifier;
          }),
          connectorManagerProvider.overrideWith(
            (ref) => _NoopConnectorManager(ref),
          ),
        ],
        child: const MaterialApp(
          home: Scaffold(body: DouyinConfigSheet()),
        ),
      ),
    );
    await tester.pump();

    await tester.enterText(
      find.byKey(const ValueKey('douyin_tracking_input')),
      '极兔速递 JT0000000000001',
    );
    await tester.pump();
    expect(find.text('已识别：极兔速递 · 单号 JT0000000000001'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('douyin_goods_input')),
      '示例保温杯',
    );
    await tester.enterText(
      find.byKey(const ValueKey('douyin_phone_tail_input')),
      '8888',
    );

    await tester.tap(find.byKey(const ValueKey('douyin_import_submit')));
    await tester.pumpAndSettle();

    expect(listNotifier.state.length, 1);
    final added = listNotifier.state.single;
    expect(added.platform, 'douyin');
    expect(added.id, 'DY_JT0000000000001');
    expect(added.trackingNumber, 'JT0000000000001');
    expect(added.courier, CourierType.jt);
    expect(added.goodsName, '示例保温杯');
    expect(DouyinCaptureStore().getPhoneLast4('JT0000000000001'), '8888');
  });
}
