// 抖音包裹合并、菜鸟货架码升级、原生队列排空与 DouyinConnector 流式更新单测
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:pickup_app/core/engine/package_identity.dart';
import 'package:pickup_app/core/parser/kuaidi_trace_parser.dart';
import 'package:pickup_app/platform/connectors/douyin_connector.dart';
import 'package:pickup_app/platform/douyin/douyin_capture_bridge.dart';
import 'package:pickup_app/platform/storage/douyin_capture_store.dart';
import 'package:pickup_app/platform/storage/hive_adapters.dart';
import 'package:pickup_app/platform/storage/hive_package.dart';
import 'package:pickup_app/platform/storage/platform_auth_store.dart';
import 'package:pickup_app/ui/providers/package_provider.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('douyin_merge_test');
    Hive.init(tempDir.path);
    if (!Hive.isAdapterRegistered(0)) Hive.registerAdapter(PackageStatusAdapter());
    if (!Hive.isAdapterRegistered(1)) Hive.registerAdapter(UrgencyLevelAdapter());
    if (!Hive.isAdapterRegistered(2)) Hive.registerAdapter(CourierTypeAdapter());
    if (!Hive.isAdapterRegistered(3)) Hive.registerAdapter(HivePackageAdapter());
    await Hive.openBox<HivePackage>(kPackagesBox);
    await Hive.openBox(kPlatformAuthBox);
    await DouyinCaptureStore.initialize();
    DouyinCaptureStore.resetMemoryFallback();
  });

  tearDown(() async {
    await Hive.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('CN_<运单号> 与 DY_<订单号> 合并：主键升级为 DY_、保留抖音平台与货架取件码', () {
    final cn = Package(
      id: 'CN_JT0000000000001',
      trackingNumber: 'JT0000000000001',
      courier: CourierType.jt,
      pickupCode: '9-9-9999',
      stationName: '青柠花园北门店菜鸟驿站',
      goodsName: '快递包裹',
      platform: 'cainiao',
      urgency: UrgencyLevel.urgent,
      status: PackageStatus.arrived,
      addedAt: DateTime(2026, 12, 22, 10),
    );
    final dy = Package(
      id: 'DY_6900000000000000001',
      trackingNumber: 'JT0000000000001',
      courier: CourierType.jt,
      goodsName: '示例品牌保温杯',
      platform: 'douyin',
      urgency: UrgencyLevel.normal,
      status: PackageStatus.transit,
      addedAt: DateTime(2026, 12, 22, 11),
    );

    expect(resolveMergedPackageId(cn, dy), 'DY_6900000000000000001');

    final notifier = PackageListNotifier();
    notifier.addPackage(cn);
    notifier.addPackage(dy);

    expect(notifier.state.length, 1);
    final merged = notifier.state.single;
    expect(merged.id, 'DY_6900000000000000001');
    expect(merged.platform, 'douyin');
    expect(merged.goodsName, '示例品牌保温杯');
    expect(merged.pickupCode, '9-9-9999');
    expect(merged.status, PackageStatus.arrived);
  });

  test('通用短信取件通知仅补全已有在途抖音包裹，不凭空伪造抖音新卡', () async {
    final bridge = DouyinCaptureBridge();
    final existingDouyin = Package(
      id: 'DY_JT0000000000001',
      trackingNumber: 'JT0000000000001',
      courier: CourierType.jt,
      goodsName: '示例手冲壶',
      platform: 'douyin',
      urgency: UrgencyLevel.normal,
      status: PackageStatus.transit,
      addedAt: DateTime(2026, 12, 22, 9),
    );

    // 1. 命中已有抖音包裹运单号 → 补全取件码并升级为 arrived
    final matchedJson = jsonEncode([
      {
        'source': 'pickup_notification',
        'packageName': 'com.android.mms',
        'text': '【青柠小区丰巢智能柜】运单号JT0000000000001已到柜，取件码12-3-4567',
      },
    ]);
    final matched = await bridge.parseNativeQueueJson(
      matchedJson,
      localPackages: [existingDouyin],
    );
    expect(matched.length, 1);
    expect(matched.single.id, 'DY_JT0000000000001');
    expect(matched.single.pickupCode, '12-3-4567');
    expect(matched.single.status, PackageStatus.arrived);

    // 2. 未命中的陌生单号短信 → 忽略，不伪造抖音卡片
    final unrelatedJson = jsonEncode([
      {
        'source': 'pickup_notification',
        'packageName': 'com.android.mms',
        'text': '【青柠小区丰巢智能柜】运单号YT0000000000001已到柜，取件码9-9-9999',
      },
    ]);
    final ignored = await bridge.parseNativeQueueJson(
      unrelatedJson,
      localPackages: [existingDouyin],
    );
    expect(ignored, isEmpty);
  });

  test('一键自动同步（accessibility_auto_sync）带卡片商品标题提示与物流页文本正确入库', () async {
    final bridge = DouyinCaptureBridge();
    final autoSyncJson = jsonEncode([
      {
        'source': 'accessibility_auto_sync',
        'packageName': 'com.ss.android.ugc.livelite',
        'lines': [
          '示例双层真空保温杯 500ml',
          '物流详情',
          '圆通速递 YT0000000000001',
          '复制',
          '2026-12-24 14:20:00 快件已到达青柠花园北门店菜鸟驿站，取件码3-2-1002',
        ],
      },
    ]);

    final parsed = await bridge.parseNativeQueueJson(
      autoSyncJson,
      localPackages: const [],
    );
    expect(parsed.length, 1);
    final pkg = parsed.single;
    expect(pkg.platform, 'douyin');
    expect(pkg.trackingNumber, 'YT0000000000001');
    expect(pkg.courier, CourierType.yt);
    expect(pkg.goodsName, contains('示例双层真空保温杯'));
    expect(pkg.pickupCode, '3-2-1002');
    expect(pkg.status, PackageStatus.arrived);
  });

  test('DouyinConnector 使用单号追轨迹并保留商品名与用户已取态', () async {
    final store = DouyinCaptureStore();
    await store.setPhoneLast4('SF0000000000001', '8888');
    String? receivedPhoneTail;

    final localPkg = Package(
      id: 'DY_SF0000000000001',
      trackingNumber: 'SF0000000000001',
      courier: CourierType.sf,
      goodsName: '示例降噪耳机',
      platform: 'douyin',
      urgency: UrgencyLevel.normal,
      status: PackageStatus.transit,
      addedAt: DateTime(2026, 12, 20, 10),
      lastFetchedAt: DateTime(2026, 12, 20, 10),
    );

    final connector = DouyinConnector(
      captureStore: store,
      getLocalPackages: () => [localPkg],
      shouldForceRefetch: () => true,
      traceFetcherOverride: (tn, {String? phoneLast4}) async {
        receivedPhoneTail = phoneLast4;
        return const KuaidiTraceResult(
          trackingNumber: 'SF0000000000001',
          courier: CourierType.sf,
          pickupCode: '9-9-9999',
          stationName: '青柠花园北门店菜鸟驿站',
          location: '青柠花园北门店菜鸟驿站',
          timelineNodes: [
            {
              'time': '2026-12-22 15:00:00',
              'text': '快件已暂存至青柠花园北门店菜鸟驿站，取件码9-9-9999',
            },
          ],
          derivedStatus: PackageStatus.arrived,
          latestDescription: '快件已暂存至青柠花园北门店菜鸟驿站，取件码9-9-9999',
        );
      },
    );

    final emitted = await connector.streamSync().toList();
    expect(receivedPhoneTail, '8888');
    expect(emitted.length, 1);
    expect(emitted.single.id, 'DY_SF0000000000001');
    expect(emitted.single.platform, 'douyin');
    expect(emitted.single.goodsName, '示例降噪耳机');
    expect(emitted.single.pickupCode, '9-9-9999');
    expect(emitted.single.status, PackageStatus.arrived);
    expect(connector.lastSyncSucceeded, isTrue);
  });

  test('CN_<运单号> 与 DY_PICKUP_<取件码> 同码合并：保留运单号并升级为 DY_<运单号>', () {
    final cn = Package(
      id: 'CN_770000000000001',
      trackingNumber: '770000000000001',
      courier: CourierType.sto,
      pickupCode: '3-2-1002',
      stationName: '青柠花园东门菜鸟驿站',
      goodsName: '快递包裹',
      platform: 'cainiao',
      urgency: UrgencyLevel.urgent,
      status: PackageStatus.arrived,
      addedAt: DateTime(2026, 12, 25, 10),
    );
    final dyPickup = Package(
      id: 'DY_PICKUP_321002',
      trackingNumber: '',
      courier: CourierType.other,
      pickupCode: '3-2-1002',
      stationName: '青柠花园东门菜鸟驿站',
      goodsName: '抖音商城包裹',
      platform: 'douyin',
      urgency: UrgencyLevel.urgent,
      status: PackageStatus.arrived,
      addedAt: DateTime(2026, 12, 25, 11),
    );

    final notifier = PackageListNotifier();
    notifier.addPackage(cn);
    notifier.addPackage(dyPickup);

    expect(notifier.state.length, 1);
    final merged = notifier.state.single;
    expect(merged.id, 'DY_770000000000001');
    expect(merged.trackingNumber, '770000000000001');
    expect(merged.platform, 'douyin');
    expect(merged.pickupCode, '3-2-1002');
    expect(merged.status, PackageStatus.arrived);
  });

  test('OCR 尾字多出 1 的近似重复单号在 addPackage 与 Hive 重载时均自动合并', () async {
    final canonical = Package(
      id: 'DY_770000000000001',
      trackingNumber: '770000000000001',
      courier: CourierType.sto,
      goodsName: '示例保温杯',
      platform: 'douyin',
      urgency: UrgencyLevel.normal,
      status: PackageStatus.transit,
      addedAt: DateTime(2026, 12, 25, 10),
    );
    final ocrDup = Package(
      id: 'DY_7700000000000011',
      trackingNumber: '7700000000000011',
      courier: CourierType.sto,
      pickupCode: '3-2-1002',
      goodsName: '抖音商城包裹',
      platform: 'douyin',
      urgency: UrgencyLevel.urgent,
      status: PackageStatus.arrived,
      addedAt: DateTime(2026, 12, 25, 12),
    );

    // 1) addPackage 实时去重
    final live = PackageListNotifier();
    live.addPackage(canonical);
    live.addPackage(ocrDup);
    expect(live.state.length, 1);
    expect(live.state.single.id, 'DY_770000000000001');
    expect(live.state.single.trackingNumber, '770000000000001');
    expect(live.state.single.pickupCode, '3-2-1002');
    expect(live.state.single.goodsName, '示例保温杯');

    // 2) 存量 Hive 脏数据冷启动自愈合并
    final box = Hive.box<HivePackage>(kPackagesBox);
    await box.clear();
    await box.put(canonical.id, HivePackage.fromPackage(canonical));
    await box.put(ocrDup.id, HivePackage.fromPackage(ocrDup));

    final reloaded = PackageListNotifier();
    expect(reloaded.state.length, 1);
    expect(reloaded.state.single.id, 'DY_770000000000001');
    expect(reloaded.state.single.trackingNumber, '770000000000001');
    expect(reloaded.state.single.pickupCode, '3-2-1002');
    expect(box.length, 1);
  });
}
