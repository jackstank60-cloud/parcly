/// 包裹身份与合并规则 - 纯 Dart（不引用 Flutter）
///
/// P11-b 后续（技术负责人、测试 10-07 定）：
/// - 淘宝物流详情页给的运单号是打码的（如 `YT12*******5678`），菜鸟给的是完整单号。
///   两边对上时合并成一张卡，ID 保留 `TB_<订单号>`。
/// - 旧版本存下的 `TB_<打码运单号>` 记录，同步时换成 `TB_<订单号>`，用户状态随记录带过去。
/// - `pickedUpAt != null` 表示用户在 App 里手动点过「已取」；同步从不清它（同步唯一会写它的是拒收态）。
library;

import '../models/package.dart';
import '../models/package_status.dart';

/// 打码单号露出的字符（前几位 + 后几位）合计至少这么多位才允许合并
const int kMinVisibleTrackingChars = 6;

/// 单号是否打码（含 `*`）
bool isMaskedTrackingNumber(String trackingNumber) => trackingNumber.contains('*');

/// 打码单号露出的字符数（非 `*` 的字符）
int visibleTrackingChars(String masked) => masked.trim().replaceAll('*', '').length;

/// 打码单号 [masked] 与完整单号 [full] 是否对得上：
/// 长度相同；完整单号不含 `*`；打码单号每一位露出的字符都与完整单号同位置字符相同（不区分大小写），
/// 即露出的前几位、后几位都对得上；露出合计至少 [kMinVisibleTrackingChars] 位。
bool maskedTrackingMatches(String masked, String full) {
  final m = masked.trim();
  final f = full.trim();
  if (!isMaskedTrackingNumber(m) || f.isEmpty || isMaskedTrackingNumber(f)) return false;
  if (m.length != f.length) return false;
  if (visibleTrackingChars(m) < kMinVisibleTrackingChars) return false;
  for (var i = 0; i < m.length; i++) {
    final c = m[i];
    if (c == '*') continue;
    if (c.toUpperCase() != f[i].toUpperCase()) return false;
  }
  return true;
}

/// 快递公司相同且已知（任一方认不出公司时不算相同，不合并）
bool sameKnownCourier(Package a, Package b) {
  final ca = a.effectiveCourier;
  return ca != CourierType.other && ca == b.effectiveCourier;
}

/// 在 [local] 里找与 [incoming] 打码/完整单号对得上的包裹：一方打码、一方完整，
/// 快递公司相同，露出位数达标。恰好命中一个返回下标；没有或命中多个返回 -1（不合并）。
int findUniqueMaskedMatch(List<Package> local, Package incoming) {
  final tn = incoming.trackingNumber.trim();
  if (tn.isEmpty) return -1;
  final incomingMasked = isMaskedTrackingNumber(tn);
  var hit = -1;
  for (var i = 0; i < local.length; i++) {
    final p = local[i];
    final ptn = p.trackingNumber.trim();
    if (ptn.isEmpty || isMaskedTrackingNumber(ptn) == incomingMasked) continue;
    final ok = incomingMasked ? maskedTrackingMatches(tn, ptn) : maskedTrackingMatches(ptn, tn);
    if (!ok || !sameKnownCourier(p, incoming) || isDistinctTaobaoOrder(p, incoming)) continue;
    if (hit != -1) return -1; // 命中多个：不合并
    hit = i;
  }
  return hit;
}

/// 旧版本存下的 `TB_<打码运单号>` 记录
bool isLegacyMaskedTaobaoId(String id) {
  if (!id.startsWith('TB_')) return false;
  final rest = id.substring(3);
  // 拆单后的 TB_<订单号>_<运单号> 不算旧 ID
  return rest.contains('*') && !rest.contains('_');
}

/// 两条都是新式 `TB_<订单号>` 且订单号不同：一定是两个包裹，打码单号再像也不合并
bool isDistinctTaobaoOrder(Package a, Package b) =>
    a.id != b.id &&
    a.id.startsWith('TB_') &&
    b.id.startsWith('TB_') &&
    !isLegacyMaskedTaobaoId(a.id) &&
    !isLegacyMaskedTaobaoId(b.id);

/// 常见快递承运商的标准单号长度校验（用于识别 OCR 尾部多出 `1`/`I`/`L` 竖线伪影）
final List<RegExp> _canonicalWaybillPatterns = [
  RegExp(r'^SF\d{12,13}$'),
  RegExp(r'^YT\d{13}$'),
  RegExp(r'^JT\d{13}$'),
  RegExp(r'^JD[A-Z0-9]{13}$'),
  RegExp(r'^77\d{13}$'),
  RegExp(r'^(?:73|75|76|78)\d{12}$'),
  RegExp(r'^(?:43|46)(?:\d{11}|\d{13})$'),
  RegExp(r'^9[78]\d{11}$'),
  RegExp(r'^DPK\d{12,13}$'),
];

final RegExp _ocrDividerSuffixReg = RegExp(r'^[1IL]$');

bool isCanonicalWaybillLength(String tn) {
  final u = tn.trim().toUpperCase();
  if (u.isEmpty) return false;
  return _canonicalWaybillPatterns.any((r) => r.hasMatch(u));
}

/// 判定两个未打码运单号是否为同一单号（含 OCR 把 `| 复制` 竖线误识为末尾 `1`/`I`/`L` 的情况）
bool isNearDuplicateTrackingNumber(String a, String b) {
  final ua = a.trim().toUpperCase();
  final ub = b.trim().toUpperCase();
  if (ua.isEmpty || ub.isEmpty) return false;
  if (isMaskedTrackingNumber(ua) || isMaskedTrackingNumber(ub)) return false;
  if (ua == ub) return true;
  if (ua.length < 12 || ub.length < 12) return false;

  if (ub.length == ua.length + 1 &&
      ub.startsWith(ua) &&
      _ocrDividerSuffixReg.hasMatch(ub.substring(ua.length)) &&
      isCanonicalWaybillLength(ua)) {
    return true;
  }
  if (ua.length == ub.length + 1 &&
      ua.startsWith(ub) &&
      _ocrDividerSuffixReg.hasMatch(ua.substring(ub.length)) &&
      isCanonicalWaybillLength(ub)) {
    return true;
  }
  return false;
}

/// 在两条运单号（含一方为空或 OCR 尾字重复）之间择优保留标准长度的规范运单号
String selectCanonicalTrackingNumber(String a, String b) {
  final ua = a.trim().toUpperCase();
  final ub = b.trim().toUpperCase();
  if (ua.isEmpty) return ub;
  if (ub.isEmpty) return ua;
  if (ua == ub) return ua;
  if (isNearDuplicateTrackingNumber(ua, ub)) {
    final aCanon = isCanonicalWaybillLength(ua);
    final bCanon = isCanonicalWaybillLength(ub);
    if (aCanon && !bCanon) return ua;
    if (bCanon && !aCanon) return ub;
    return ua.length <= ub.length ? ua : ub;
  }
  return keepFullTrackingNumber(a, b);
}

/// 合并后用哪个 ID：
/// - 新来的是 `TB_<订单号>`，而本地是旧的 `TB_<打码运单号>` 或 `CN_<运单号>` 时换成新 ID；
/// - `CN_<运单号>` 与 `DY_<...>` 合并时优先升为 `DY_<订单号|运单号>`（绝不用 `DY_PICKUP_*` 覆盖已有运单号）；
/// - 两个 `DY_*` 合并时，`DY_PICKUP_*` 永远让位给带订单号/运单号的 ID；
/// - 两个近似重复的 OCR 运单号 `DY_<tn>` 合并时保留标准长度运单号对应的 ID；
/// - 其余保留本地 ID。
String resolveMergedPackageId(Package existing, Package incoming) {
  final inc = incoming.id;
  if (existing.id == inc) return existing.id;
  if (inc.startsWith('TB_') && !isLegacyMaskedTaobaoId(inc)) {
    if (isLegacyMaskedTaobaoId(existing.id) || existing.id.startsWith('CN_')) {
      return inc;
    }
    return existing.id;
  }
  if (existing.id.startsWith('TB_') && !isLegacyMaskedTaobaoId(existing.id) && inc.startsWith('CN_')) {
    return existing.id;
  }
  if (inc.startsWith('DY_') && existing.id.startsWith('CN_')) {
    if (inc.startsWith('DY_PICKUP_') && existing.trackingNumber.trim().isNotEmpty) {
      return 'DY_${existing.trackingNumber.trim().toUpperCase()}';
    }
    return inc;
  }
  if (existing.id.startsWith('DY_') && inc.startsWith('CN_')) {
    if (existing.id.startsWith('DY_PICKUP_') && incoming.trackingNumber.trim().isNotEmpty) {
      return 'DY_${incoming.trackingNumber.trim().toUpperCase()}';
    }
    return existing.id;
  }
  if (existing.id.startsWith('DY_') && inc.startsWith('DY_')) {
    final existingRest = existing.id.substring(3);
    final incomingRest = inc.substring(3);
    final existingIsPickup = existingRest.startsWith('PICKUP_');
    final incomingIsPickup = incomingRest.startsWith('PICKUP_');
    if (existingIsPickup && !incomingIsPickup) return inc;
    if (!existingIsPickup && incomingIsPickup) return existing.id;

    final existingIsDerived = existingIsPickup ||
        (existing.trackingNumber.trim().isNotEmpty &&
            existingRest.toUpperCase() == existing.trackingNumber.trim().toUpperCase());
    final incomingIsDerived = incomingIsPickup ||
        (incoming.trackingNumber.trim().isNotEmpty &&
            incomingRest.toUpperCase() == incoming.trackingNumber.trim().toUpperCase());
    if (existingIsDerived && !incomingIsDerived) return inc;
    if (!existingIsDerived && incomingIsDerived) return existing.id;

    if (existingIsDerived &&
        incomingIsDerived &&
        isNearDuplicateTrackingNumber(existing.trackingNumber, incoming.trackingNumber)) {
      return 'DY_${selectCanonicalTrackingNumber(existing.trackingNumber, incoming.trackingNumber)}';
    }
  }
  return existing.id;
}

/// 合并时单号不降级：本地已是完整单号、新来的是打码单号时保留本地的
String keepFullTrackingNumber(String existing, String candidate) {
  if (isMaskedTrackingNumber(candidate) && existing.trim().isNotEmpty && !isMaskedTrackingNumber(existing)) {
    return existing;
  }
  return candidate;
}

/// 用户在 App 里手动处理过（点过「已取」或已归档），菜鸟/平台同步不能把它改回待取件。
///
/// 平台签收和用户点已取都是 pickedUp，区别只在 pickedUpAt：只有用户手动操作会写它，
/// 撤销（restorePackage）会清掉它。自动归档的前提也是 pickedUpAt 不为空。
bool isUserHandledPickup(Package p) =>
    p.status == PackageStatus.archived || (p.status == PackageStatus.pickedUp && p.pickedUpAt != null);

/// 日志里代替包裹 ID：只留平台前缀（如 `TB_…`、`CN_…`），ID 里含订单号 / 运单号，不能打进日志
String packageIdForLog(String id) {
  final i = id.indexOf('_');
  return i <= 0 ? '…' : '${id.substring(0, i + 1)}…';
}
