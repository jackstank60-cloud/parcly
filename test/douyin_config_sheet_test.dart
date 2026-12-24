// 抖音商城一键自动同步与备用手动导入面板 Widget 测试（全合成样本）
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pickup_app/core/models/package.dart';
import 'package:pickup_app/platform/connectors/connector_manager.dart';
import 'package:pickup_app/platform/connectors/platform_connector.dart';
import 'package:pickup_app/platform/douyin/douyin_capture_bridge.dart';
import 'package:pickup_app/platform/storage/douyin_capture_store.dart';
import 'package:pickup_app/ui/providers/douyin_capture_provider.dart';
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

class _FakeBridge extends DouyinCaptureBridge {
  final bool accessibilityEnabled;
  bool startAutoSyncCalled = false;

  _FakeBridge({this.accessibilityEnabled = false});

  @override
  Future<DouyinNativePermissions> getPermissionsStatus() async =>
      DouyinNativePermissions(accessibilityEnabled: accessibilityEnabled);

  @override
  Future<DouyinAutoSyncProgress> getAutoSyncState() async =>
      const DouyinAutoSyncProgress();

  @override
  Future<void> syncConfigToNative() async {}

  @override
  Future<DouyinAutoSyncStartResult> startAutoSync() async {
    startAutoSyncCalled = true;
    return const DouyinAutoSyncStartResult(
      started: true,
      targetPackage: 'com.ss.android.ugc.livelite',
    );
  }
}

void main() {
  setUp(() {
    DouyinCaptureStore.resetMemoryFallback();
  });

  testWidgets('未授权无障碍时主按钮为「去开启无障碍授权」，备用手动输入框默认折叠', (tester) async {
    final bridge = _FakeBridge(accessibilityEnabled: false);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          douyinCaptureProvider.overrideWith(
            (ref) => DouyinCaptureNotifier(ref, bridge: bridge),
          ),
          packageListProvider.overrideWith((ref) => _MemPackageList()),
          connectorManagerProvider.overrideWith(
            (ref) => _NoopConnectorManager(ref),
          ),
        ],
        child: const MaterialApp(
          home: Scaffold(body: DouyinConfigSheet()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('douyin_enable_accessibility_btn')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('douyin_tracking_input')), findsNothing);
  });

  testWidgets('已授权无障碍时主按钮为「一键自动同步抖音订单」，点击触发自动同步', (tester) async {
    final bridge = _FakeBridge(accessibilityEnabled: true);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          douyinCaptureProvider.overrideWith(
            (ref) => DouyinCaptureNotifier(ref, bridge: bridge),
          ),
          packageListProvider.overrideWith((ref) => _MemPackageList()),
          connectorManagerProvider.overrideWith(
            (ref) => _NoopConnectorManager(ref),
          ),
        ],
        child: const MaterialApp(
          home: Scaffold(body: DouyinConfigSheet()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final syncBtn = find.byKey(const ValueKey('douyin_auto_sync_btn'));
    expect(syncBtn, findsOneWidget);
    await tester.tap(syncBtn);
    await tester.pump();
    expect(bridge.startAutoSyncCalled, isTrue);
  });

  testWidgets('展开底部备用手动导入后输入合成运单号，写入 platform=douyin 包裹', (tester) async {
    late _MemPackageList listNotifier;
    final bridge = _FakeBridge(accessibilityEnabled: false);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          douyinCaptureProvider.overrideWith(
            (ref) => DouyinCaptureNotifier(ref, bridge: bridge),
          ),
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
    await tester.pumpAndSettle();

    // 滚动并展开底部折叠的备用手动导入区
    final fallbackTile = find.byKey(const ValueKey('douyin_manual_fallback_tile'));
    await tester.ensureVisible(fallbackTile);
    await tester.tap(fallbackTile);
    await tester.pumpAndSettle();

    final trackingInput = find.byKey(const ValueKey('douyin_tracking_input'));
    await tester.ensureVisible(trackingInput);
    await tester.enterText(trackingInput, '极兔速递 JT0000000000001');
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

    final submitBtn = find.byKey(const ValueKey('douyin_import_submit'));
    await tester.ensureVisible(submitBtn);
    await tester.tap(submitBtn);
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
