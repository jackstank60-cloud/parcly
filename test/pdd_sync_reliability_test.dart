import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:pickup_app/core/engine/logistics_status_engine.dart';
import 'package:pickup_app/platform/connectors/connector_manager.dart';
import 'package:pickup_app/platform/connectors/pdd_connector.dart';
import 'package:pickup_app/platform/connectors/platform_connector.dart';
import 'package:pickup_app/platform/storage/hive_adapters.dart';
import 'package:pickup_app/platform/storage/hive_package.dart';
import 'package:pickup_app/platform/sync/sync_history_manager.dart';
import 'package:pickup_app/ui/providers/package_provider.dart';
import 'package:pickup_app/ui/screens/cainiao/cainiao_station_web_screen.dart';

Package _makePkg(PackageStatus status, {String id = 'PDD_990101-000000000000001'}) {
  return Package(
    id: id,
    trackingNumber: 'JT0000000000001',
    courier: CourierType.jt,
    urgency: UrgencyLevel.normal,
    status: status,
    addedAt: DateTime(2026, 11, 1),
    platform: 'pdd',
  );
}

class _CancelTrackConnector implements PlatformConnector {
  bool streamCancelled = false;
  bool cancelSyncCalled = false;

  @override
  String get platformId => 'pdd';

  @override
  String get displayName => '拼多多';

  @override
  Future<bool> isAuthenticated() async => true;

  @override
  Future<void> cancelSync() async {
    cancelSyncCalled = true;
  }

  @override
  String? get lastIssue => null;

  @override
  bool get lastSyncSucceeded => false;

  @override
  void clearLastIssue() {}

  @override
  Stream<Package> streamSync() {
    late final StreamController<Package> controller;
    controller = StreamController<Package>(
      onCancel: () {
        streamCancelled = true;
      },
    );
    return controller.stream;
  }
}

void main() {
  group('PDD Cookie UID 提取', () {
    test('提取 pdd_user_id 与 pdduid，忽略非法字符', () {
      expect(
        extractPddUidFromCookieString('foo=1; pdd_user_id=9000000001; bar=2'),
        '9000000001',
      );
      expect(
        extractPddUidFromCookieString('pdduid=8000000002; PDDAccessToken=abc'),
        '8000000002',
      );
      expect(extractPddUidFromCookieString('PDDAccessToken=abc'), isEmpty);
    });
  });

  group('PDD 详情补全优先级与时间预算', () {
    test('活跃包裹严格排在历史已完成订单之前', () {
      final arrived = pddEnrichPriority(_makePkg(PackageStatus.arrived));
      final delivering = pddEnrichPriority(_makePkg(PackageStatus.delivering));
      final transit = pddEnrichPriority(_makePkg(PackageStatus.transit));
      final pending = pddEnrichPriority(_makePkg(PackageStatus.pendingShipment));
      final fakeActive = pddEnrichPriority(
        _makePkg(PackageStatus.pickedUp),
        localActive: true,
      );
      final historicalDone = pddEnrichPriority(
        _makePkg(PackageStatus.pickedUp),
        localActive: false,
      );

      expect(arrived, lessThan(delivering));
      expect(delivering, lessThan(transit));
      expect(transit, lessThan(pending));
      expect(pending, lessThan(fakeActive));
      expect(fakeActive, lessThan(historicalDone));
    });

    test('时间预算判定精确到截止时间', () {
      final deadline = DateTime(2026, 11, 10, 12, 0, 15);
      expect(
        pddEnrichBudgetExhausted(deadline, now: DateTime(2026, 11, 10, 12, 0, 14)),
        isFalse,
      );
      expect(
        pddEnrichBudgetExhausted(deadline, now: DateTime(2026, 11, 10, 12, 0, 15)),
        isTrue,
      );
      expect(
        pddEnrichBudgetExhausted(deadline, now: DateTime(2026, 11, 10, 12, 0, 16)),
        isTrue,
      );
    });
  });

  group('PDD goods_express 深挖短路（保留 P44 假完成回滚）', () {
    test('fakePickedUp + order.html 官方已签收且最新轨迹确系签收 → 跳过耗时深挖', () {
      final skip = shouldSkipPddExpressDeepDive(
        fakePickedUp: true,
        baseStatus: PackageStatus.pickedUp,
        pddStatus: 'SIGNED',
        pddStatusDesc: '已签收',
        rawTraces: const [
          {
            'time': '2026-11-01 10:00:00',
            'status': 'ARRIVAL',
            'info': '快件已到达【示例北转运中心】',
          },
          {
            'time': '2026-11-02 18:30:00',
            'status': 'SIGNED',
            'info': '快件已签收，签收人：本人签收',
          },
        ],
      );
      expect(skip, isTrue);
    });

    test('fakePickedUp + rawTraces 为空 → 不得跳过深挖（P44 保护）', () {
      final skip = shouldSkipPddExpressDeepDive(
        fakePickedUp: true,
        baseStatus: PackageStatus.pickedUp,
        pddStatus: 'SIGNED',
        pddStatusDesc: '已签收',
        rawTraces: const [],
      );
      expect(skip, isFalse);
    });

    test('fakePickedUp + 最新轨迹仍在运输中 → 不得跳过深挖（P44 保护）', () {
      final skip = shouldSkipPddExpressDeepDive(
        fakePickedUp: true,
        baseStatus: PackageStatus.pickedUp,
        pddStatus: 'SIGNED',
        pddStatusDesc: '已签收',
        rawTraces: const [
          {
            'time': '2026-11-05 02:02:00',
            'status': 'TRANSPORT',
            'info': '您的快件离开【示例南转运中心】，已发往【示例北转运中心】',
          },
        ],
      );
      expect(skip, isFalse);
    });

    test('非 fakePickedUp 的已完结订单 → 直接跳过深挖', () {
      final skip = shouldSkipPddExpressDeepDive(
        fakePickedUp: false,
        baseStatus: PackageStatus.pickedUp,
        pddStatus: '',
        pddStatusDesc: '',
        rawTraces: null,
      );
      expect(skip, isTrue);
    });
  });

  group('ConnectorManager 超时显式取消流订阅', () {
    late Directory tempDir;
    late ProviderContainer container;

    setUpAll(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      if (!Hive.isAdapterRegistered(0)) Hive.registerAdapter(PackageStatusAdapter());
      if (!Hive.isAdapterRegistered(1)) Hive.registerAdapter(UrgencyLevelAdapter());
      if (!Hive.isAdapterRegistered(2)) Hive.registerAdapter(CourierTypeAdapter());
      if (!Hive.isAdapterRegistered(3)) Hive.registerAdapter(HivePackageAdapter());
    });

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('parcly_pdd_cancel_');
      Hive.init(tempDir.path);
      await Hive.openBox<HivePackage>(kPackagesBox);
      await SyncHistoryManager.initialize();
      container = ProviderContainer();
    });

    tearDown(() async {
      container.dispose();
      await Hive.close();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('单腿超时同时触发 stream.cancel 与 connector.cancelSync', () async {
      final c = _CancelTrackConnector();
      final manager = container.read(connectorManagerProvider);

      await manager.syncWithConnectors(
        [c],
        perPlatformTimeout: const Duration(milliseconds: 120),
      );

      expect(c.cancelSyncCalled, isTrue);
      expect(c.streamCancelled, isTrue);
      expect(manager.lastIssue, contains('拼多多'));
    });

    test('Hive 启动自愈自动清理已落库的 PO- 父单与多多买菜无物流卡，保留真实快递单与待发货单', () async {
      final box = Hive.box<HivePackage>(kPackagesBox);
      await box.add(
        HivePackage.fromPackage(
          Package(
            id: 'PDD_PO-990101-000000000000001',
            trackingNumber: 'PO-990101-000000000000001',
            courier: CourierType.other,
            goodsName: '拼多多包裹',
            urgency: UrgencyLevel.normal,
            status: PackageStatus.transit,
            addedAt: DateTime(2026, 11, 1),
            platform: 'pdd',
          ),
        ),
      );
      // 多多买菜子单误入 Hive：有商品名，但无快递公司、无真实运单号、无轨迹却标成运送中
      await box.add(
        HivePackage.fromPackage(
          Package(
            id: 'PDD_990101-000000000000010',
            trackingNumber: '990101-000000000000010',
            courier: CourierType.other,
            goodsName: '示例四川春见耙耙柑小果',
            description: '',
            urgency: UrgencyLevel.normal,
            status: PackageStatus.transit,
            addedAt: DateTime(2026, 11, 1),
            platform: 'pdd',
          ),
        ),
      );
      // 合法待发货单：尚未有运单号但 status 为 pendingShipment，应保留
      await box.add(
        HivePackage.fromPackage(
          Package(
            id: 'PDD_990101-000000000000011',
            trackingNumber: '990101-000000000000011',
            courier: CourierType.other,
            goodsName: '示例待发货商品',
            description: '',
            urgency: UrgencyLevel.normal,
            status: PackageStatus.pendingShipment,
            addedAt: DateTime(2026, 11, 2),
            platform: 'pdd',
          ),
        ),
      );
      await box.add(
        HivePackage.fromPackage(
          Package(
            id: 'PDD_990101-000000000000002',
            trackingNumber: 'JT0000000000001',
            courier: CourierType.jt,
            goodsName: '示例美白牙膏',
            description: '您的快件正在派送中',
            urgency: UrgencyLevel.normal,
            status: PackageStatus.delivering,
            addedAt: DateTime(2026, 11, 2),
            platform: 'pdd',
          ),
        ),
      );

      final freshContainer = ProviderContainer();
      addTearDown(freshContainer.dispose);
      final loaded = freshContainer.read(packageListProvider);

      expect(
        loaded.map((p) => p.id).toSet(),
        {'PDD_990101-000000000000002', 'PDD_990101-000000000000011'},
      );
      // 再次通过 addPackage 注入 PO- 卡也应被拦截
      freshContainer.read(packageListProvider.notifier).addPackage(
            Package(
              id: 'PDD_PO-990102-000000000000003',
              trackingNumber: 'PO-990102-000000000000003',
              courier: CourierType.other,
              goodsName: '拼多多包裹',
              urgency: UrgencyLevel.normal,
              status: PackageStatus.transit,
              addedAt: DateTime(2026, 11, 2),
              platform: 'pdd',
            ),
          );
      expect(
        freshContainer.read(packageListProvider).map((p) => p.id).toSet(),
        {'PDD_990101-000000000000002', 'PDD_990101-000000000000011'},
      );
    });
  });

  group('PDD 非快递父单 PO-、多多买菜子单与空壳占位卡过滤', () {
    final connector = PddH5Connector();

    test('PO- 前缀被识别为非快递父单，普通数字单号不受影响', () {
      expect(isPddNonExpressOrderSn('PO-990101-000000000000001'), isTrue);
      expect(isPddNonExpressOrderSn('po-990101-000000000000001'), isTrue);
      expect(isPddNonExpressOrderSn('PDD_PO-990101-000000000000001'), isTrue);
      expect(isPddNonExpressOrderSn('990101-000000000000001'), isFalse);
    });

    test('_extractOrders 丢弃 PO- 多多买菜无快递子单，仅放行显式带快递单号/承运商的子单', () {
      final raw = jsonEncode({
        'orders': [
          {
            'order_sn': 'PO-990101-000000000000001',
            'sub_orders': [
              {
                'order_sn': '990101-000000000000012',
                'goods_name': '示例耙耙柑小果',
                'order_status_prompt': '已提货',
              },
            ],
          },
          {
            'order_sn': 'PO-990101-000000000000002',
            'sub_orders': [
              {
                'order_sn': '990101-000000000000003',
                'tracking_number': 'JT0000000000001',
                'shipping_name': '极兔速递',
                'goods_name': '示例牙膏套装',
                'order_status_prompt': '待收货',
                'tracking_desc': '您的快件离开【示例南转运中心】，已发往【示例北转运中心】',
              },
            ],
          },
        ],
      });
      final extracted = connector.extractOrdersForTest(raw);
      expect(extracted, hasLength(1));
      expect(extracted.single['order_sn'], '990101-000000000000003');
    });

    test('已提货/已自提属于严格签收标签，且菜鸟身份码脚本与地址有效', () {
      expect(LogisticsStatusEngine.isStrictOrderSignedLabel('已提货'), isTrue);
      expect(LogisticsStatusEngine.isStrictOrderSignedLabel('已自提'), isTrue);
      expect(kCainiaoStationHomeUrl, contains('pages-fast.m.taobao.com'));
      expect(buildCainiaoIdentityCodeClickScript(), contains('身份码'));
    });

    test('_parseOrder 丢弃 PO-、空壳对象、待付款/拼团中/多多买菜订单', () {
      expect(
        connector.parseOrderForTest({
          'order_sn': 'PO-990101-000000000000001',
          'goods_name': '拼多多包裹',
        }),
        isNull,
      );
      expect(
        connector.parseOrderForTest({
          'order_sn': '990101-000000000000004',
        }),
        isNull,
      );
      expect(
        connector.parseOrderForTest({
          'order_sn': '990101-000000000000005',
          'goods_name': '示例未付款商品',
          'order_status_prompt': '待付款',
        }),
        isNull,
      );
      expect(
        connector.parseOrderForTest({
          'order_sn': '990101-000000000000006',
          'goods_name': '示例拼团商品',
          'order_status_prompt': '拼团中',
        }),
        isNull,
      );
      expect(
        connector.parseOrderForTest({
          'order_sn': '990101-000000000000007',
          'goods_name': '示例蔬菜包',
          'order_status_prompt': '多多买菜待自提',
        }),
        isNull,
      );
    });

    test('裸已完成无轨迹项 hasExplicitActiveSignal=false 且排在真活跃在途之后', () {
      final active = connector.parseOrderForTest({
        'order_sn': '990101-000000000000008',
        'goods_name': '示例牙膏',
        'order_status_prompt': '待收货',
        'tracking_desc': '运输中 离开【示例南转运中心】',
      });
      final bareCompleted = connector.parseOrderForTest({
        'order_sn': '990101-000000000000009',
        'goods_name': '示例旧商品',
        'order_status_prompt': '已完成',
      });

      expect(active, isNotNull);
      expect(active!.hasExplicitActiveSignal, isTrue);
      expect(bareCompleted, isNotNull);
      expect(bareCompleted!.hasExplicitActiveSignal, isFalse);

      expect(
        pddEnrichPriority(
          active.package,
          hasExplicitActiveSignal: active.hasExplicitActiveSignal,
        ),
        lessThan(
          pddEnrichPriority(
            bareCompleted.package,
            hasExplicitActiveSignal: bareCompleted.hasExplicitActiveSignal,
          ),
        ),
      );
    });
  });
}
