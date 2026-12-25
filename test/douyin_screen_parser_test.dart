// 抖音端侧无障碍读屏、通知栏与剪贴板解析单测（全合成样本，见 docs/合成样本约定.md）
import 'package:flutter_test/flutter_test.dart';
import 'package:pickup_app/core/models/package.dart';
import 'package:pickup_app/core/models/package_status.dart';
import 'package:pickup_app/core/parser/douyin_screen_parser.dart';

void main() {
  final fixedNow = DateTime(2026, 12, 22, 18, 0);

  group('DouyinScreenParser.isDouyinOrderOrLogisticsScreen', () {
    test('抖音物流详情页命中前置闸门', () {
      const lines = [
        '物流详情',
        '极兔速递',
        '运单号 JT0000000000001',
        '复制',
        '便携咖啡手冲壶不锈钢款',
        '12-22 14:20',
        '【示例市】快件已暂存至青柠花园北门店菜鸟驿站，取件码9-9-9999',
      ];
      expect(DouyinScreenParser.isDouyinOrderOrLogisticsScreen(lines), isTrue);
    });

    test('刷短视频与评论区界面被前置闸门拦截，不误抓', () {
      const feedLines = [
        '推荐',
        '关注',
        '商城',
        '@示例创作者',
        '今天分享一个开箱视频 #好物推荐',
        '12.3万',
        '评论 8901',
        '收藏',
        '转发',
      ];
      expect(DouyinScreenParser.isDouyinOrderOrLogisticsScreen(feedLines), isFalse);
    });
  });

  group('DouyinScreenParser.parseScreenLines', () {
    test('提取完整抖音物流详情页字段与时间轴', () {
      const lines = [
        '物流详情',
        '官方物流',
        '极兔速递',
        '运单号：JT0000000000001',
        '订单编号：6900000000000000001',
        '收件人 138****0000 号码保护中',
        '示例品牌陶瓷保温杯500ml',
        '¥89.00',
        '待取件',
        '今天 14:20',
        '【示例市】快件已暂存至青柠花园北门店菜鸟驿站，取件码 9-9-9999，请及时取件',
        '12-22 08:10',
        '【示例市】快递员正在派送中，请保持电话畅通',
        '12-21 20:30',
        '快件已到达示例南转运中心',
      ];

      final parsed = DouyinScreenParser.parseScreenLines(lines, now: fixedNow);
      expect(parsed.trackingNumber, 'JT0000000000001');
      expect(parsed.orderId, '6900000000000000001');
      expect(parsed.courier, CourierType.jt);
      expect(parsed.pickupCode, '9-9-9999');
      expect(parsed.stationName, contains('菜鸟驿站'));
      expect(parsed.phoneLast4, '0000');
      expect(parsed.goodsName, '示例品牌陶瓷保温杯500ml');
      expect(parsed.derivedStatus, PackageStatus.arrived);
      expect(parsed.timelineNodes.length, 3);
      expect(parsed.timelineNodes.first['time'], '2026-12-22 14:20:00');
      expect(parsed.buildPackageId(), 'DY_6900000000000000001');

      final pkg = parsed.toPackage(now: fixedNow);
      expect(pkg.platform, 'douyin');
      expect(pkg.id, 'DY_6900000000000000001');
      expect(pkg.displayOrderSn, '6900000000000000001');
      expect(pkg.parsedTimeline.length, 3);
    });

    test('排除 11 位手机号和 18 位纯数字订单编号，不误判为运单号', () {
      const phone = '138' '0000' '1111';
      const lines = [
        '订单详情',
        '订单编号 6900000000000000002',
        '联系电话 $phone',
        '待发货',
      ];
      final parsed = DouyinScreenParser.parseScreenLines(lines, now: fixedNow);
      expect(parsed.hasTracking, isFalse);
      expect(parsed.orderId, '6900000000000000002');
    });

    test('无订单号时主键回退为 DY_<运单号> 且 displayOrderSn 为空', () {
      const lines = [
        '物流详情',
        '顺丰速运 SF0000000000001',
        '手机尾号 8888',
        '12-22 10:00 快件已发往示例南转运中心',
      ];
      final parsed = DouyinScreenParser.parseScreenLines(lines, now: fixedNow);
      expect(parsed.trackingNumber, 'SF0000000000001');
      expect(parsed.courier, CourierType.sf);
      expect(parsed.phoneLast4, '8888');
      expect(parsed.buildPackageId(), 'DY_SF0000000000001');

      final pkg = parsed.toPackage(now: fixedNow);
      expect(pkg.displayOrderSn, '');
    });
  });

  group('DouyinScreenParser.parseText (通知/剪贴板)', () {
    test('解析复制的中通纯数字单号与取件通知', () {
      final clip = DouyinScreenParser.parseText('中通快递 78000000000001');
      expect(clip.trackingNumber, '78000000000001');
      expect(clip.courier, CourierType.zto);

      final notice = DouyinScreenParser.parseText(
        '【青柠小区丰巢智能柜】您的包裹已存入快递柜，取件码12-3-4567，运单号YT0000000000001',
      );
      expect(notice.trackingNumber, 'YT0000000000001');
      expect(notice.courier, CourierType.yt);
      expect(notice.pickupCode, '12-3-4567');
      expect(notice.stationName, contains('丰巢'));
      expect(notice.derivedStatus, PackageStatus.arrived);
    });

    test('清理 OCR 竖线「| 复制」误识为单号末尾 1/I/l 的噪音', () {
      final stoOcr = DouyinScreenParser.parseScreenLines(const [
        '物流详情',
        '申通快递 7700000000000011 复制',
        '运单号',
      ]);
      expect(stoOcr.trackingNumber, '770000000000001');
      expect(stoOcr.courier, CourierType.sto);

      final jtOcr = DouyinScreenParser.parseScreenLines(const [
        '物流详情',
        '极兔速递 JT0000000000001I 复制',
      ]);
      expect(jtOcr.trackingNumber, 'JT0000000000001');
      expect(jtOcr.courier, CourierType.jt);
    });
  });
}
