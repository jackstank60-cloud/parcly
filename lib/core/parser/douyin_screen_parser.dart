/// 抖音商城端侧文本与页面解析器 - 纯 Dart（不依赖 Flutter / Hive / WebView）
///
/// 统一处理以下来源的原始文本或无障碍读屏行序列：
/// 1. 抖音 / 抖音商城版 / 抖音极速版「物流详情 / 我的订单」无障碍读屏文本
/// 2. 抖音发货/到件系统推送通知与驿站/短信取件码通知
/// 3. 用户在抖音复制运单号后的剪贴板文本或手动粘贴导入文本
library;

import 'dart:convert';

import '../engine/logistics_status_engine.dart';
import '../models/package.dart';
import '../models/package_status.dart';
import '../sanitizer/goods_name_cleaner.dart';
import 'pickup_point_name.dart';
import 'trace_time.dart';

/// 抖音包裹捕获来源类型
enum DouyinCaptureSource {
  accessibilitySilent,
  accessibilityManual,
  douyinNotification,
  pickupNotification,
  clipboard,
  manualInput,
}

/// 端侧解析结果（不可变值对象）
class DouyinParsedCapture {
  final String trackingNumber;
  final String orderId;
  final CourierType courier;
  final String goodsName;
  final String pickupCode;
  final String stationName;
  final String phoneLast4;
  final List<Map<String, String>> timelineNodes;
  final PackageStatus derivedStatus;
  final String latestDescription;

  const DouyinParsedCapture({
    this.trackingNumber = '',
    this.orderId = '',
    this.courier = CourierType.other,
    this.goodsName = '',
    this.pickupCode = '',
    this.stationName = '',
    this.phoneLast4 = '',
    this.timelineNodes = const [],
    this.derivedStatus = PackageStatus.transit,
    this.latestDescription = '',
  });

  bool get hasTracking => trackingNumber.trim().isNotEmpty;

  bool get hasPickupCode => pickupCode.trim().isNotEmpty;

  bool get hasUsefulData => hasTracking || hasPickupCode;

  /// 生成稳定的抖音包裹主键：`DY_<订单号>` 优先，否则 `DY_<运单号>` 或 `DY_PICKUP_<码>`
  String buildPackageId() {
    final oid = orderId.trim();
    if (oid.isNotEmpty) return 'DY_$oid';
    final tn = trackingNumber.trim().toUpperCase();
    if (tn.isNotEmpty) return 'DY_$tn';
    final cleanCode = pickupCode.trim().toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    return 'DY_PICKUP_$cleanCode';
  }

  /// 转换为领域模型 [Package]
  Package toPackage({DateTime? now}) {
    final ts = now ?? DateTime.now();
    final tn = trackingNumber.trim().toUpperCase();
    final resolvedCourier = courier != CourierType.other
        ? courier
        : courierFromTrackingNumber(tn);
    final rawTimeline = timelineNodes.isNotEmpty ? jsonEncode(timelineNodes) : null;
    final cleanGoods = goodsName.trim().isNotEmpty ? goodsName.trim() : '抖音商城包裹';
    final desc = latestDescription.trim().isNotEmpty
        ? latestDescription.trim()
        : (timelineNodes.isNotEmpty ? (timelineNodes.first['text'] ?? '') : '');

    return Package(
      id: buildPackageId(),
      trackingNumber: tn,
      courier: resolvedCourier,
      pickupCode: pickupCode.trim(),
      location: stationName.trim(),
      originalStation: stationName.trim(),
      description: desc,
      urgency: LogisticsStatusEngine.urgencyFor(
        status: derivedStatus,
        pickupCode: pickupCode.trim(),
      ),
      status: derivedStatus,
      addedAt: ts,
      lastFetchedAt: ts,
      goodsName: cleanGoods,
      platform: 'douyin',
      stationName: stationName.trim().isNotEmpty ? stationName.trim() : null,
      rawTimelineJson: rawTimeline,
    );
  }
}

class DouyinScreenParser {
  DouyinScreenParser._();

  static final List<({CourierType courier, RegExp pattern})> _carrierPatterns = [
    (
      courier: CourierType.sf,
      pattern: RegExp(r'(?<![A-Z0-9])SF\d{12,15}(?![A-Z0-9])', caseSensitive: false),
    ),
    (
      courier: CourierType.jd,
      pattern: RegExp(r'(?<![A-Z0-9])JD[A-Z0-9]{11,15}(?![A-Z0-9])', caseSensitive: false),
    ),
    (
      courier: CourierType.jt,
      pattern: RegExp(r'(?<![A-Z0-9])JT\d{12,15}(?![A-Z0-9])', caseSensitive: false),
    ),
    (
      courier: CourierType.yt,
      pattern: RegExp(r'(?<![A-Z0-9])YT\d{12,15}(?![A-Z0-9])', caseSensitive: false),
    ),
    (
      courier: CourierType.db,
      pattern: RegExp(r'(?<![A-Z0-9])DPK\d{12,15}(?![A-Z0-9])', caseSensitive: false),
    ),
    (
      courier: CourierType.sto,
      pattern: RegExp(r'(?<![A-Z0-9])ST\d{12,15}(?![A-Z0-9])', caseSensitive: false),
    ),
    (
      courier: CourierType.sto,
      pattern: RegExp(r'(?<!\d)77\d{13}(?!\d)'),
    ),
    (
      courier: CourierType.zto,
      pattern: RegExp(r'(?<!\d)(?:73|75|76|78)\d{12}(?!\d)'),
    ),
    (
      courier: CourierType.yd,
      pattern: RegExp(r'(?<!\d)(?:43|46)\d{11,13}(?!\d)'),
    ),
    (
      courier: CourierType.ems,
      pattern: RegExp(
        r'(?<![A-Z0-9])(?:9[78]\d{11}|E[A-Z]\d{9}[A-Z]{2})(?![A-Z0-9])',
        caseSensitive: false,
      ),
    ),
  ];

  static final RegExp _keywordTrackingReg = RegExp(
    r'(?:运单号|快递单号|物流单号|单号)\s*[:：#]?\s*([A-Za-z0-9]{10,20})(?![A-Za-z0-9])',
  );
  static final RegExp _bareTrackingReg = RegExp(r'^[A-Za-z0-9]{10,20}$');
  static final RegExp _orderIdReg = RegExp(
    r'(?:订单编号|订单号)\s*[:：]?\s*(\d{15,22})(?!\d)',
  );

  static final RegExp _mobilePhoneReg = RegExp(r'^1[3-9]\d{9}$');
  static final RegExp _dateTimeStampReg = RegExp(r'^20[123]\d{10,14}$');
  static final RegExp _unixMillisReg = RegExp(r'^1[6789]\d{9,12}$');
  static final RegExp _longNumericOrderIdReg = RegExp(r'^\d{18,}$');
  static final RegExp _digitsOnlyReg = RegExp(r'^\d+$');

  // 取件码提取（货架码如 3-2-1002、柜机码、后N位凭证）
  static final RegExp _pickupCodeDashReg = RegExp(
    r'''(?:取件码|提货码|取货码|凭码|货架号?)\s*[:：为是]?\s*[【\[\(（"“']?\s*([A-Za-z0-9]{1,4}-[A-Za-z0-9]{1,4}(?:-[A-Za-z0-9]{1,6})?)\s*[】\]\)）"”']?''',
  );
  static final RegExp _pickupCodePlainReg = RegExp(
    r'''(?:取件码|提货码|取货码|凭码|取货凭证)\s*[:：为是]?\s*[【\[\(（"“']?\s*([A-Za-z0-9]{4,10})\s*[】\]\)）"”']?''',
  );
  static final RegExp _pickupTailReg = RegExp(
    r'(?:取件出示|出示|凭)?(?:快递)?(?:单号)?后([四五\d]+)位\s*[:：为是]?\s*([0-9A-Za-z]{4,6})',
  );
  static final RegExp _standaloneShelfCodeReg = RegExp(
    r'(?<![A-Za-z0-9-])([A-Za-z]?\d{1,3}-\d{1,3}-\d{2,5})(?![A-Za-z0-9-])',
  );

  // 手机号后 4 位（供顺丰等承运商查件）
  static final RegExp _maskedPhoneReg = RegExp(r'1\d{2}\*{4}(\d{4})');
  static final RegExp _tailPhoneReg = RegExp(
    r'(?:手机尾号|收件人尾号|尾号|后四位|后4位)\s*[:：为是]?\s*(\d{4})(?!\d)',
  );

  // 时间行与内联时间提取
  static final RegExp _inlineTimeReg = RegExp(
    r'((?:20\d{2}[-/.年]\s*)?\d{1,2}[-/.月]\d{1,2}[日号]?\s+\d{1,2}[:：]\d{2}(?:[:：]\d{2})?)',
  );
  static final RegExp _relativeTimeReg = RegExp(
    r'^(今天|昨天|前天)\s*(\d{1,2})[:：](\d{2})(?:[:：](\d{2}))?$',
  );
  static final RegExp _dateLinePrefixReg = RegExp(r'^\d{2,4}[-/.:]\d{1,2}');
  static final RegExp _hanCharReg = RegExp(r'[\u4e00-\u9fa5]');

  static const List<String> _douyinPageAnchors = [
    '物流详情',
    '查看物流',
    '官方物流',
    '运单号',
    '快递单号',
    '物流单号',
    '订单详情',
    '订单编号',
    '我的订单',
    '待收货',
    '待取件',
    '取件码',
    '提货码',
    '已代收',
    '包裹已签收',
    '包裹派送中',
    '包裹运输中',
    '等待揽收',
    '商家已发货',
    '预计送达',
  ];

  static const List<String> _notificationKeywords = [
    '取件码',
    '驿站',
    '货架',
    '提货码',
    '取货码',
    '已代收',
    '已签收',
    '运单号',
    '快递单号',
    '物流单号',
    '已发货',
    '丰巢',
    '兔喜',
    '快递柜',
    '自提点',
    '派送中',
    '已到达',
    '抖音商城',
  ];

  static const List<String> _logisticsSignalWords = [
    '快件',
    '包裹',
    '已签收',
    '已代收',
    '暂存',
    '存入',
    '放入',
    '派送',
    '派件',
    '揽收',
    '已发出',
    '发往',
    '离开',
    '到达',
    '转运中心',
    '分拨中心',
    '驿站',
    '快递柜',
    '丰巢',
    '兔喜',
    '取件码',
    '商家已发货',
    '已出库',
    '快递员',
  ];

  static const Set<String> _shortStatusTags = {
    '已下单',
    '已发货',
    '已揽收',
    '运输中',
    '派送中',
    '派件中',
    '待取件',
    '已到站',
    '已代收',
    '已签收',
    '已拒收',
    '已退回',
  };

  static const List<String> _uiNoiseWords = [
    '查看物流',
    '物流详情',
    '复制',
    '客服',
    '返回',
    '分享',
    '更多',
    '确认收货',
    '申请售后',
    '再来一单',
    '运单号',
    '快递单号',
    '物流单号',
    '订单号',
    '订单编号',
    '联系快递员',
    '拨打电话',
    '投诉',
    '评价',
    '已发货',
    '运输中',
    '派送中',
    '已签收',
    '已代收',
    '待取件',
    '菜鸟驿站',
    '取件码',
    '提货码',
    '取货码',
    '手机号',
    '收货地址',
    '在线咨询',
    '催发货',
    '延长收货',
    '修改地址',
    '举报',
    '官方客服',
    '隐私保护',
    '号码保护',
    '虚拟号',
    '抖音商城',
    '猜你喜欢',
    '为你推荐',
    '全部订单',
    '我的订单',
    '预计',
    '送达',
    '实付',
    '共1件',
    '共2件',
    '联系商家',
    '退换',
  ];

  /// 静默无障碍抓单前置闸门：判定当前抖音窗口是否为「订单 / 物流」页面，
  /// 避免在刷短视频、看直播或评论区误抓普通数字。
  static bool isDouyinOrderOrLogisticsScreen(List<String> lines) {
    if (lines.isEmpty) return false;
    final joined = lines.join('\n');
    var anchorHits = 0;
    for (final anchor in _douyinPageAnchors) {
      if (joined.contains(anchor)) {
        anchorHits++;
      }
    }
    if (anchorHits >= 2) return true;
    if (anchorHits == 1) {
      // 单锚点时要求文本里同时出现明确的运单号或取件码
      final parsed = parseText(joined);
      return parsed.hasUsefulData;
    }
    return false;
  }

  /// 通知文本是否与物流/取件相关
  static bool isNotificationRelevant(String text) {
    if (text.trim().isEmpty) return false;
    for (final kw in _notificationKeywords) {
      if (text.contains(kw)) return true;
    }
    return false;
  }

  /// 解析纯文本（系统通知、剪贴板、手动粘贴导入）
  static DouyinParsedCapture parseText(
    String rawText, {
    DateTime? now,
    bool allowBareUnknownCode = false,
  }) {
    final normalized = rawText.replaceAll('\r', '\n').trim();
    if (normalized.isEmpty) return const DouyinParsedCapture();

    final lines = normalized
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    return _parseCore(
      lines: lines,
      joined: normalized,
      now: now,
      allowBareUnknownCode: allowBareUnknownCode,
    );
  }

  /// 解析无障碍读屏行列表（含商品名遴选与页面轨迹节点提取）
  static DouyinParsedCapture parseScreenLines(
    List<String> lines, {
    DateTime? now,
  }) {
    final cleaned = lines
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (cleaned.isEmpty) return const DouyinParsedCapture();

    final joined = cleaned.join('\n');
    return _parseCore(
      lines: cleaned,
      joined: joined,
      now: now,
      allowBareUnknownCode: false,
    );
  }

  static DouyinParsedCapture _parseCore({
    required List<String> lines,
    required String joined,
    DateTime? now,
    required bool allowBareUnknownCode,
  }) {
    final orderId = _extractOrderId(joined);
    final trackHit = _extractTrackingAndCarrier(
      joined,
      allowBareUnknownCode: allowBareUnknownCode,
    );
    var tracking = trackHit.tracking;
    var courier = trackHit.courier;

    if (courier == CourierType.other) {
      courier = courierFromName(joined);
    }
    if (courier == CourierType.other && tracking.isNotEmpty) {
      courier = courierFromTrackingNumber(tracking);
    }

    final pickupCode = _extractPickupCode(joined);
    final stationName = _extractStationName(joined);
    final phoneLast4 = _extractPhoneLast4(joined);
    final timelineNodes = _extractTimelineNodes(lines, now: now);
    final goodsName = _extractLikelyGoodsName(
      lines,
      trackingNumber: tracking,
      orderId: orderId,
      stationName: stationName,
      timelineNodes: timelineNodes,
    );

    final isPending = (joined.contains('待发货') ||
            joined.contains('等待揽收') ||
            joined.contains('等待商家发货')) &&
        timelineNodes.isEmpty &&
        pickupCode.isEmpty;
    final isSigned = _looksSignedScreen(joined, timelineNodes);

    final PackageStatus status;
    if (timelineNodes.isNotEmpty || pickupCode.isNotEmpty || isPending || isSigned) {
      status = LogisticsStatusEngine.derive(
        events: timelineNodes,
        isPendingShipment: isPending,
        isOrderSigned: isSigned,
        pickupCode: pickupCode,
        now: now,
      ).status;
    } else if (joined.contains('派送中') || joined.contains('正在派件')) {
      status = PackageStatus.delivering;
    } else if (joined.contains('待取件') ||
        joined.contains('已代收') ||
        joined.contains('已到驿站')) {
      status = PackageStatus.arrived;
    } else {
      status = PackageStatus.transit;
    }

    final latestDesc = timelineNodes.isNotEmpty
        ? (timelineNodes.first['text'] ?? '')
        : _pickFallbackDescription(lines);

    return DouyinParsedCapture(
      trackingNumber: tracking,
      orderId: orderId,
      courier: courier,
      goodsName: goodsName,
      pickupCode: pickupCode,
      stationName: stationName,
      phoneLast4: phoneLast4,
      timelineNodes: timelineNodes,
      derivedStatus: status,
      latestDescription: latestDesc,
    );
  }

  static String _extractOrderId(String text) {
    final m = _orderIdReg.firstMatch(text);
    return m?.group(1)?.trim() ?? '';
  }

  static final RegExp _copyDividerReg = RegExp(r'([A-Za-z0-9])\s*[|｜丨Il]\s*复制');
  static final RegExp _spuriousTrailingOneBeforeCopyReg = RegExp(
    r'(?<![A-Za-z0-9])(SF\d{13}|YT\d{13}|JT\d{13}|JD[A-Z0-9]{13}|77\d{13}|(?:73|75|76|78)\d{12}|(?:43|46)\d{11}|(?:43|46)\d{13}|9[78]\d{11})1(?=\s*复制)',
    caseSensitive: false,
  );

  /// 清理抖音物流页 OCR 把运单号右侧竖线「| 复制」误识为尾部 `1`/`I`/`l` 的噪音
  static String sanitizeOcrCopyDivider(String text) {
    return text
        .replaceAllMapped(_copyDividerReg, (m) => '${m.group(1)} 复制')
        .replaceAllMapped(_spuriousTrailingOneBeforeCopyReg, (m) => m.group(1)!);
  }

  static ({String tracking, CourierType courier}) _extractTrackingAndCarrier(
    String rawText, {
    required bool allowBareUnknownCode,
  }) {
    final text = sanitizeOcrCopyDivider(rawText);
    // 1. 强特征快递单号规则
    for (final entry in _carrierPatterns) {
      for (final match in entry.pattern.allMatches(text)) {
        final candidate = match.group(0)!.toUpperCase();
        if (_isValidTrackingCandidate(candidate, text, match.start)) {
          return (tracking: candidate, courier: entry.courier);
        }
      }
    }

    // 2. 关键词锚定兜底（运单号 / 快递单号 / 物流单号 / 单号）
    for (final match in _keywordTrackingReg.allMatches(text)) {
      final candidate = match.group(1)!.toUpperCase();
      if (_isValidTrackingCandidate(candidate, text, match.start)) {
        return (
          tracking: candidate,
          courier: courierFromTrackingNumber(candidate),
        );
      }
    }

    // 3. 手动导入单个裸单号兜底（如用户输入了一串 10~20 位非手机号单号）
    if (allowBareUnknownCode) {
      final compact = text.replaceAll(RegExp(r'\s+'), '').toUpperCase();
      if (_bareTrackingReg.hasMatch(compact) &&
          _isValidTrackingCandidate(compact, compact, 0)) {
        return (
          tracking: compact,
          courier: courierFromTrackingNumber(compact),
        );
      }
    }

    return (tracking: '', courier: CourierType.other);
  }

  static bool _isValidTrackingCandidate(
    String candidate,
    String fullText,
    int startIndex,
  ) {
    if (candidate.length < 10 || candidate.length > 20) return false;
    if (_mobilePhoneReg.hasMatch(candidate)) return false;
    if (_dateTimeStampReg.hasMatch(candidate)) return false;
    if (_unixMillisReg.hasMatch(candidate)) return false;
    if (_longNumericOrderIdReg.hasMatch(candidate)) return false;

    // 排除紧挨在「订单号 / 订单编号 / 交易号 / 流水号」后的纯数字内部单号
    if (_digitsOnlyReg.hasMatch(candidate)) {
      final windowStart = (startIndex - 12).clamp(0, fullText.length);
      final prefixWindow = fullText.substring(windowStart, startIndex);
      if (prefixWindow.contains('订单') ||
          prefixWindow.contains('交易号') ||
          prefixWindow.contains('流水号') ||
          prefixWindow.contains('商户单号') ||
          prefixWindow.contains('商品ID')) {
        return false;
      }
    }

    // 排除全同数字（如 000000000000），允许含前导零的合成单号（如 JT0000000000001）
    final digits = candidate.replaceAll(RegExp(r'\D'), '');
    if (digits.isNotEmpty && digits.split('').toSet().length <= 1) {
      return false;
    }

    return true;
  }

  static String _extractPickupCode(String text) {
    final dashMatch = _pickupCodeDashReg.firstMatch(text);
    if (dashMatch != null) {
      final code = dashMatch.group(1)!.trim().toUpperCase();
      if (_isValidPickupCode(code)) return code;
    }

    final tailMatch = _pickupTailReg.firstMatch(text);
    if (tailMatch != null) {
      final count = tailMatch.group(1)!.trim();
      final digits = tailMatch.group(2)!.trim().toUpperCase();
      return '后$count位 $digits';
    }

    final plainMatch = _pickupCodePlainReg.firstMatch(text);
    if (plainMatch != null) {
      final code = plainMatch.group(1)!.trim().toUpperCase();
      if (_isValidPickupCode(code)) return code;
    }

    if (text.contains('驿站') ||
        text.contains('货架') ||
        text.contains('代收') ||
        text.contains('取件') ||
        text.contains('丰巢') ||
        text.contains('兔喜')) {
      for (final m in _standaloneShelfCodeReg.allMatches(text)) {
        final code = m.group(1)!.trim().toUpperCase();
        if (!code.startsWith('202') && _isValidPickupCode(code)) {
          return code;
        }
      }
    }
    return '';
  }

  static bool _isValidPickupCode(String code) {
    if (code.length < 3 || code.length > 14) return false;
    if (code.contains('*')) return false;
    if (_mobilePhoneReg.hasMatch(code)) return false;
    if (RegExp(r'^\d{10,}$').hasMatch(code)) return false;
    return true;
  }

  static String _extractStationName(String text) {
    final direct = extractPickupPointName(text);
    if (direct.isNotEmpty) return direct;

    // 逐行扫描，防止跨行换行导致正则漏命中
    for (final line in text.split('\n')) {
      final hit = extractPickupPointName(line);
      if (hit.isNotEmpty) return hit;
    }
    return '';
  }

  static String _extractPhoneLast4(String text) {
    final masked = _maskedPhoneReg.firstMatch(text);
    if (masked != null) return masked.group(1)!;
    final tail = _tailPhoneReg.firstMatch(text);
    if (tail != null) return tail.group(1)!;
    return '';
  }

  /// 从无障碍读屏行序列提取物流轨迹节点列表（最新在前，时间规范为 yyyy-MM-dd HH:mm:ss）
  static List<Map<String, String>> _extractTimelineNodes(
    List<String> lines, {
    DateTime? now,
  }) {
    final nodes = <Map<String, String>>[];
    final seen = <String>{};

    void addNode(String time, String text, {String tag = ''}) {
      final cleanText = text.trim();
      if (cleanText.length < 4) return;
      if (!_looksLikeLogisticsNode(cleanText)) return;
      final key = '$time|$cleanText';
      if (!seen.add(key)) return;
      nodes.add({
        'time': time,
        'text': cleanText,
        if (tag.isNotEmpty) 'tag': tag,
      });
    }

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];

      // 情况 A：整行就是时间（支持标准日期时间或 今天/昨天 HH:mm）
      final pureTime = _parseLineTime(line, now: now);
      if (pureTime != null) {
        var tag = '';
        var desc = '';

        // 优先向后看 1~2 行找状态标签与轨迹正文
        for (var j = i + 1; j < lines.length && j <= i + 2; j++) {
          final next = lines[j];
          if (_parseLineTime(next, now: now) != null) break;
          if (_shortStatusTags.contains(next) && tag.isEmpty) {
            tag = next;
            continue;
          }
          if (_looksLikeLogisticsNode(next)) {
            desc = next;
            break;
          }
        }

        // 若后面没找到，向前看 1~2 行（兼容「正文在上、时间在下」布局）
        if (desc.isEmpty) {
          for (var j = i - 1; j >= 0 && j >= i - 2; j--) {
            final prev = lines[j];
            if (_parseLineTime(prev, now: now) != null) break;
            if (_shortStatusTags.contains(prev) && tag.isEmpty) {
              tag = prev;
              continue;
            }
            if (_looksLikeLogisticsNode(prev)) {
              desc = prev;
              break;
            }
          }
        }

        if (desc.isNotEmpty) {
          addNode(pureTime, desc, tag: tag);
        }
        continue;
      }

      // 情况 B：同一行内既含时间又含轨迹正文
      final inlineMatch = _inlineTimeReg.firstMatch(line);
      if (inlineMatch != null) {
        final rawTime = inlineMatch.group(1)!;
        final normalizedTime = normalizeTraceTime(rawTime, now: now);
        if (normalizedTime != null) {
          final rest = line.replaceFirst(rawTime, '').trim();
          if (rest.length >= 4) {
            addNode(normalizedTime, rest);
          }
        }
      }
    }

    nodes.sort((a, b) => (b['time'] ?? '').compareTo(a['time'] ?? ''));
    return nodes;
  }

  static String? _parseLineTime(String line, {DateTime? now}) {
    final s = line.trim();
    if (s.isEmpty || s.length > 26) return null;

    final rel = _relativeTimeReg.firstMatch(s);
    if (rel != null) {
      final base = (now ?? DateTime.now()).toUtc().add(const Duration(hours: 8));
      final offsetDays = switch (rel.group(1)) {
        '昨天' => -1,
        '前天' => -2,
        _ => 0,
      };
      final target = DateTime.utc(base.year, base.month, base.day)
          .add(Duration(days: offsetDays));
      final hh = rel.group(2)!.padLeft(2, '0');
      final mm = rel.group(3)!.padLeft(2, '0');
      final ss = (rel.group(4) ?? '00').padLeft(2, '0');
      final month = target.month.toString().padLeft(2, '0');
      final day = target.day.toString().padLeft(2, '0');
      return normalizeTraceTime(
        '${target.year}-$month-$day $hh:$mm:$ss',
        now: now,
      );
    }

    return normalizeTraceTime(s, now: now);
  }

  static bool _looksLikeLogisticsNode(String text) {
    if (text.length < 4) return false;
    for (final kw in _logisticsSignalWords) {
      if (text.contains(kw)) return true;
    }
    return false;
  }

  static bool _looksSignedScreen(
    String joined,
    List<Map<String, String>> timelineNodes,
  ) {
    if (timelineNodes.isNotEmpty) {
      // 有时间轴时交由 LogisticsStatusEngine 根据最新节点判定，避免页面标题误判
      return false;
    }
    return joined.contains('包裹已签收') ||
        joined.contains('本人已签收') ||
        joined.contains('已签收，签收人');
  }

  static String _pickFallbackDescription(List<String> lines) {
    for (final line in lines) {
      if (_looksLikeLogisticsNode(line) && line.length <= 120) {
        return line;
      }
    }
    return '';
  }

  static String _extractLikelyGoodsName(
    List<String> lines, {
    required String trackingNumber,
    required String orderId,
    required String stationName,
    required List<Map<String, String>> timelineNodes,
  }) {
    final timelineTexts = timelineNodes.map((n) => n['text'] ?? '').toSet();
    final candidates = <String>[];

    for (final raw in lines) {
      final line = raw.trim();
      if (line.length < 4 || line.length > 52) continue;
      if (!_hanCharReg.hasMatch(line)) continue;
      if (trackingNumber.isNotEmpty &&
          line.toUpperCase().contains(trackingNumber.toUpperCase())) {
        continue;
      }
      if (orderId.isNotEmpty && line.contains(orderId)) continue;
      if (stationName.isNotEmpty && line.contains(stationName)) continue;
      if (timelineTexts.contains(line)) continue;
      if (_looksLikeLogisticsNode(line)) continue;
      if (_shortStatusTags.contains(line)) continue;
      if (line.startsWith('¥') || line.startsWith('￥')) continue;
      if (_dateLinePrefixReg.hasMatch(line)) continue;
      if (_parseLineTime(line) != null) continue;
      if (_uiNoiseWords.any(line.contains)) continue;
      // 排除常见店铺抬头
      if (line.endsWith('旗舰店') || line.endsWith('专卖店') || line.endsWith('小店')) {
        continue;
      }
      candidates.add(line);
    }

    if (candidates.isEmpty) return '';
    final best = candidates.firstWhere(
      (c) => c.length >= 6 && c.length <= 32,
      orElse: () => candidates.first,
    );
    return GoodsNameCleaner.clean(best, maxLength: 28);
  }
}
