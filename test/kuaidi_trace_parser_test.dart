// 菜鸟单号详情 MTOP + 快递100 H5 轨迹解析单测（全合成样本）
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pickup_app/core/models/package.dart';
import 'package:pickup_app/core/models/package_status.dart';
import 'package:pickup_app/core/parser/kuaidi_trace_parser.dart';

void main() {
  final fixedNow = DateTime(2026, 12, 22, 18, 0);

  test('解析菜鸟单号详情 JSONP：提取轨迹、取件码、驿站名与状态', () {
    final payload = jsonEncode({
      'ret': ['SUCCESS::调用成功'],
      'data': {
        'cpName': '圆通速递',
        'stationName': '青柠花园北门店菜鸟驿站',
        'takeCode': '9-9-9999',
        'transitList': [
          {
            'time': '2026-12-22 15:10:00',
            'desc': '【示例市】快件已到达青柠花园北门店菜鸟驿站，取件码9-9-9999',
          },
          {
            'time': '2026-12-22 09:00:00',
            'desc': '【示例市】快递员正在派送中',
          },
        ],
      },
    });
    final jsonp = 'mtopjsonp1($payload)';

    final result = KuaidiTraceParser.parseCainiaoMailNoJson(
      jsonp,
      trackingNumber: 'YT0000000000001',
      now: fixedNow,
    );

    expect(result, isNotNull);
    expect(result!.courier, CourierType.yt);
    expect(result.pickupCode, '9-9-9999');
    expect(result.stationName, '青柠花园北门店菜鸟驿站');
    expect(result.derivedStatus, PackageStatus.arrived);
    expect(result.timelineNodes.length, 2);
    expect(result.timelineNodes.first['time'], '2026-12-22 15:10:00');
  });

  test('解析快递100 /query JSON：在途派送状态与串单校验', () {
    final okJson = jsonEncode({
      'status': '200',
      'com': 'jtexpress',
      'nu': 'JT0000000000001',
      'state': '5',
      'data': [
        {
          'ftime': '2026-12-22 11:30:00',
          'context': '【示例市】快递员正在派件，请保持电话畅通',
        },
        {
          'ftime': '2026-12-21 22:00:00',
          'context': '快件已离开示例南转运中心，发往示例市',
        },
      ],
    });

    final hit = KuaidiTraceParser.parseKuaidi100Json(
      okJson,
      trackingNumber: 'JT0000000000001',
      now: fixedNow,
    );
    expect(hit, isNotNull);
    expect(hit!.courier, CourierType.jt);
    expect(hit.derivedStatus, PackageStatus.delivering);
    expect(hit.timelineNodes.length, 2);

    // 串单保护：响应 nu 与查询单号不一致时拒绝
    final mismatched = KuaidiTraceParser.parseKuaidi100Json(
      okJson,
      trackingNumber: 'YT0000000000001',
      now: fixedNow,
    );
    expect(mismatched, isNull);
  });

  test('快递100 DOM 兜底文本解析：自动提取驿站与取件码', () {
    const domText = '''
快递查询结果
2026-12-22 16:05:00
快件已存入青柠小区丰巢快递柜，取件码12-3-4567
2026-12-22 08:30:00
快件已到达示例市网点
''';
    final res = KuaidiTraceParser.parseKuaidi100DomText(
      domText,
      trackingNumber: 'SF0000000000001',
      now: fixedNow,
    );
    expect(res, isNotNull);
    expect(res!.courier, CourierType.sf);
    expect(res.pickupCode, '12-3-4567');
    expect(res.stationName, contains('丰巢'));
    expect(res.derivedStatus, PackageStatus.arrived);
    expect(res.timelineNodes.length, 2);
  });
}
