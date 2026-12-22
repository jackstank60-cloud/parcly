/// 通用运单轨迹解析器（菜鸟单号详情 MTOP + 快递100 H5 响应/DOM） - 纯 Dart
///
/// 供 `DouyinConnector` 在下拉刷新与后台同步时，根据已入库运单号拉取最新物流轨迹、
/// 取件码与驿站名，并交由 `LogisticsStatusEngine` 统一推导包裹状态。
library;

import 'dart:convert';

import '../engine/logistics_status_engine.dart';
import '../models/package.dart';
import '../models/package_status.dart';
import 'douyin_screen_parser.dart';
import 'pickup_point_name.dart';
import 'trace_time.dart';

class KuaidiTraceResult {
  final String trackingNumber;
  final CourierType courier;
  final String pickupCode;
  final String stationName;
  final String location;
  final List<Map<String, String>> timelineNodes;
  final PackageStatus derivedStatus;
  final String latestDescription;

  const KuaidiTraceResult({
    required this.trackingNumber,
    required this.courier,
    this.pickupCode = '',
    this.stationName = '',
    this.location = '',
    this.timelineNodes = const [],
    required this.derivedStatus,
    this.latestDescription = '',
  });
}

class KuaidiTraceParser {
  KuaidiTraceParser._();

  static final RegExp _jsonpPrefixReg = RegExp(r'^[A-Za-z_$][\w$]*\s*\(');
  static final RegExp _shelfCodeReg = RegExp(r'^\d{1,3}-\d{1,3}-\d{2,5}$');
  static final RegExp _shortCodeReg = RegExp(r'^(?=.*\d)[A-Za-z0-9\-]{3,12}$');
  static final RegExp _longDigitsReg = RegExp(r'^\d{10,}$');
  static final RegExp _phoneReg = RegExp(r'^1[3-9]\d{9}$');
  static final RegExp _datePrefixReg = RegExp(r'^\d{4}-\d{2}-\d{2}');

  static const Map<String, CourierType> _kuaidi100ComMap = {
    'shunfeng': CourierType.sf,
    'jd': CourierType.jd,
    'zhongtong': CourierType.zto,
    'yunda': CourierType.yd,
    'yuantong': CourierType.yt,
    'shentong': CourierType.sto,
    'ems': CourierType.ems,
    'youzhengguonei': CourierType.ems,
    'youzhengbk': CourierType.ems,
    'jtexpress': CourierType.jt,
    'debangkuaidi': CourierType.db,
    'debangwuliu': CourierType.db,
    'huitongkuaidi': CourierType.best,
  };

  /// 剥离 JSONP 外壳
  static String stripJsonp(String raw) {
    var s = raw.trim();
    final m = _jsonpPrefixReg.firstMatch(s);
    if (m != null && s.endsWith(')')) {
      s = s.substring(m.end, s.length - 1).trim();
    }
    return s;
  }

  /// 解析菜鸟 `mtop.cnwireless.cnlogisticdetailservice.wapquerylogisticpackagebymailno` 响应
  static KuaidiTraceResult? parseCainiaoMailNoJson(
    String rawJson, {
    required String trackingNumber,
    DateTime? now,
  }) {
    try {
      final s = stripJsonp(rawJson);
      if (s.isEmpty) return null;
      final decoded = jsonDecode(s);
      if (decoded is! Map<String, dynamic>) return null;
      final data = decoded['data'];
      if (data is! Map<String, dynamic>) return null;

      var pickupCode = '';
      var stationName = '';
      var cpName = '';
      var isSignedHint = false;
      final nodes = <Map<String, String>>[];
      final seenNodes = <String>{};

      const codeKeys = [
        'takeCode',
        'fetchCode',
        'pickupCode',
        'shelfCode',
        'pickCode',
        'pickupNo',
        'takeNo',
        'fetchNo',
        'codeValue',
        'pickupCodeText',
      ];
      const stationKeys = [
        'stationName',
        'siteName',
        'stationDesc',
        'pickupPointName',
        'siteAddrName',
      ];
      const cpKeys = ['cpName', 'expressCompanyName', 'cpCode', 'companyName'];
      const traceListKeys = [
        'transitList',
        'traceList',
        'fullTraceDetail',
        'logisticDetail',
        'detailList',
      ];

      void tryAddNode(Map<String, dynamic> m) {
        final rawTime = m['time'] ?? m['opTime'] ?? m['timeStr'] ?? m['ftime'];
        final rawText = (m['desc'] ??
                m['standerdDesc'] ??
                m['opDesc'] ??
                m['context'] ??
                m['statusDesc'] ??
                '')
            .toString()
            .trim();
        final normTime = normalizeTraceTime(rawTime, now: now);
        if (normTime == null || rawText.isEmpty) return;
        final tag = (m['action'] ?? m['status'] ?? m['tag'] ?? '').toString().trim();
        final key = '$normTime|$rawText';
        if (!seenNodes.add(key)) return;
        nodes.add({
          'time': normTime,
          'text': rawText,
          if (tag.isNotEmpty) 'tag': tag,
        });
      }

      void walk(dynamic node) {
        if (node is Map) {
          final m = node.cast<String, dynamic>();
          for (final k in codeKeys) {
            final v = m[k]?.toString().trim() ?? '';
            if (_isPlausibleCode(v)) {
              final incomingShelf = _shelfCodeReg.hasMatch(v);
              final currentShelf = _shelfCodeReg.hasMatch(pickupCode);
              if (pickupCode.isEmpty || (incomingShelf && !currentShelf)) {
                pickupCode = v;
              }
            }
          }
          for (final k in stationKeys) {
            final st = m[k]?.toString().trim() ?? '';
            if (st.isNotEmpty && stationName.isEmpty) stationName = st;
          }
          for (final k in cpKeys) {
            final cp = m[k]?.toString().trim() ?? '';
            if (cp.isNotEmpty && cpName.isEmpty) cpName = cp;
          }
          final statusText = (m['statusDesc'] ?? m['logisticsStatus'] ?? '').toString();
          if (statusText == 'SIGN' ||
              LogisticsStatusEngine.isStrictOrderSignedLabel(statusText)) {
            isSignedHint = true;
          }
          for (final listKey in traceListKeys) {
            final listVal = m[listKey];
            if (listVal is List) {
              for (final item in listVal) {
                if (item is Map) {
                  tryAddNode(item.cast<String, dynamic>());
                }
              }
            }
          }
          for (final val in m.values) {
            walk(val);
          }
        } else if (node is List) {
          for (final item in node) {
            walk(item);
          }
        }
      }

      walk(data);

      if (nodes.isEmpty && pickupCode.isEmpty) return null;
      nodes.sort((a, b) => (b['time'] ?? '').compareTo(a['time'] ?? ''));

      return _buildResult(
        trackingNumber: trackingNumber,
        courierHint: cpName,
        pickupCode: pickupCode,
        stationName: stationName,
        nodes: nodes,
        isOrderSigned: isSignedHint,
        now: now,
      );
    } catch (_) {
      return null;
    }
  }

  /// 解析快递100 `/query` 接口 JSON 响应
  static KuaidiTraceResult? parseKuaidi100Json(
    String rawJson, {
    required String trackingNumber,
    DateTime? now,
  }) {
    try {
      final s = stripJsonp(rawJson);
      if (s.isEmpty) return null;
      final decoded = jsonDecode(s);
      if (decoded is! Map<String, dynamic>) return null;

      // 校验单号（若响应含 nu，必须与当前查询单号一致，防止串单）
      final respNu = (decoded['nu'] ?? '').toString().trim();
      if (respNu.isNotEmpty &&
          respNu.toUpperCase() != trackingNumber.trim().toUpperCase()) {
        return null;
      }

      final rawList = decoded['data'];
      if (rawList is! List || rawList.isEmpty) return null;

      final nodes = <Map<String, String>>[];
      final seen = <String>{};
      for (final item in rawList) {
        if (item is! Map) continue;
        final m = item.cast<String, dynamic>();
        final rawTime = m['ftime'] ?? m['time'];
        final text = (m['context'] ?? '').toString().trim();
        final normTime = normalizeTraceTime(rawTime, now: now);
        if (normTime == null || text.isEmpty) continue;
        final tag = (m['status'] ?? '').toString().trim();
        final key = '$normTime|$text';
        if (!seen.add(key)) continue;
        nodes.add({
          'time': normTime,
          'text': text,
          if (tag.isNotEmpty) 'tag': tag,
        });
      }

      if (nodes.isEmpty) return null;
      nodes.sort((a, b) => (b['time'] ?? '').compareTo(a['time'] ?? ''));

      final com = (decoded['com'] ?? '').toString().trim().toLowerCase();
      final stateCode = (decoded['state'] ?? '').toString().trim();
      final courier = _kuaidi100ComMap[com] ??
          courierFromName(com);

      return _buildResult(
        trackingNumber: trackingNumber,
        explicitCourier: courier,
        courierHint: com,
        nodes: nodes,
        isOrderSigned: stateCode == '3',
        now: now,
      );
    } catch (_) {
      return null;
    }
  }

  /// 快递100 H5 渲染 DOM 文本兜底解析
  static KuaidiTraceResult? parseKuaidi100DomText(
    String bodyText, {
    required String trackingNumber,
    DateTime? now,
  }) {
    if (bodyText.trim().isEmpty) return null;
    final parsed = DouyinScreenParser.parseText(bodyText, now: now);
    if (parsed.timelineNodes.isEmpty && !parsed.hasPickupCode) return null;

    return _buildResult(
      trackingNumber: trackingNumber,
      explicitCourier: parsed.courier,
      pickupCode: parsed.pickupCode,
      stationName: parsed.stationName,
      nodes: parsed.timelineNodes,
      isOrderSigned: false,
      now: now,
    );
  }

  static KuaidiTraceResult _buildResult({
    required String trackingNumber,
    CourierType explicitCourier = CourierType.other,
    String courierHint = '',
    String pickupCode = '',
    String stationName = '',
    required List<Map<String, String>> nodes,
    required bool isOrderSigned,
    DateTime? now,
  }) {
    var resolvedCode = pickupCode.trim();
    var resolvedStation = stationName.trim();

    // 从最新轨迹文本中补提取件码与驿站名
    for (final node in nodes) {
      final text = node['text'] ?? '';
      if (resolvedCode.isEmpty) {
        final parsed = DouyinScreenParser.parseText(text, now: now);
        if (parsed.hasPickupCode) resolvedCode = parsed.pickupCode;
      }
      if (resolvedStation.isEmpty) {
        final st = extractPickupPointName(text);
        if (st.isNotEmpty) resolvedStation = st;
      }
      if (resolvedCode.isNotEmpty && resolvedStation.isNotEmpty) break;
    }

    var courier = explicitCourier;
    if (courier == CourierType.other && courierHint.isNotEmpty) {
      courier = courierFromName(courierHint);
    }
    if (courier == CourierType.other) {
      courier = courierFromTrackingNumber(trackingNumber);
    }

    final derived = LogisticsStatusEngine.derive(
      events: nodes,
      isOrderSigned: isOrderSigned,
      pickupCode: resolvedCode,
      now: now,
    );

    return KuaidiTraceResult(
      trackingNumber: trackingNumber.trim().toUpperCase(),
      courier: courier,
      pickupCode: resolvedCode,
      stationName: resolvedStation,
      location: resolvedStation,
      timelineNodes: nodes,
      derivedStatus: derived.status,
      latestDescription: nodes.isNotEmpty ? (nodes.first['text'] ?? '') : '',
    );
  }

  static bool _isPlausibleCode(String v) {
    if (v.isEmpty || v.length > 14) return false;
    if (v.contains('*')) return false;
    if (_longDigitsReg.hasMatch(v)) return false;
    if (_phoneReg.hasMatch(v)) return false;
    if (_datePrefixReg.hasMatch(v)) return false;
    return _shelfCodeReg.hasMatch(v) || _shortCodeReg.hasMatch(v);
  }
}
