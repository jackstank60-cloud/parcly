/// 抖音商城端侧采集桥接层（Android Native MethodChannel + 剪贴板自动检测）
///
/// 职责：
/// 1. 查询/引导开启 Android 无障碍、通知使用权与可选悬浮窗权限；
/// 2. 排空原生 [DouyinCaptureQueue] 落盘事件并调用纯 Dart [DouyinScreenParser] 转换为 [Package]；
/// 3. 在 App 切回前台时检测剪贴板中的新运单号，生成一次性候选卡片供 UI 提示确认。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/models/package.dart';
import '../../core/models/package_status.dart';
import '../../core/parser/douyin_screen_parser.dart';
import '../../core/utils/stable_hash.dart';
import '../storage/douyin_capture_store.dart';
import '../storage/platform_auth_store.dart';

const String kDouyinCaptureChannelName = 'com.example.pickup_app/douyin_capture';

/// Android 原生采集通道权限状态快照
class DouyinNativePermissions {
  final bool accessibilityEnabled;
  final bool notificationListenerEnabled;
  final bool overlayEnabled;
  final int pendingCount;

  const DouyinNativePermissions({
    this.accessibilityEnabled = false,
    this.notificationListenerEnabled = false,
    this.overlayEnabled = false,
    this.pendingCount = 0,
  });

  bool get anyNativeCaptureEnabled =>
      accessibilityEnabled || notificationListenerEnabled;
}

/// 前台剪贴板检测到的抖音候选包裹
class DouyinClipboardCandidate {
  final int rawHash;
  final DouyinParsedCapture parsed;

  const DouyinClipboardCandidate({
    required this.rawHash,
    required this.parsed,
  });

  String get trackingNumber => parsed.trackingNumber;
  CourierType get courier => parsed.courier;
}

/// 发起「一键自动同步抖音订单」的启动结果
class DouyinAutoSyncStartResult {
  final bool started;
  final String reason;
  final String targetPackage;

  const DouyinAutoSyncStartResult({
    required this.started,
    this.reason = '',
    this.targetPackage = '',
  });
}

/// 原生无障碍自动巡检的实时状态与结束回执
class DouyinAutoSyncProgress {
  final bool running;
  final bool finished;
  final String reason;
  final int capturedCount;
  final String stageText;

  const DouyinAutoSyncProgress({
    this.running = false,
    this.finished = false,
    this.reason = '',
    this.capturedCount = 0,
    this.stageText = '',
  });

  factory DouyinAutoSyncProgress.fromMap(Map<Object?, Object?> raw) {
    return DouyinAutoSyncProgress(
      running: raw['running'] == true,
      finished: raw['finished'] == true,
      reason: (raw['reason'] ?? '').toString(),
      capturedCount: (raw['capturedCount'] as num?)?.toInt() ?? 0,
      stageText: (raw['stageText'] ?? '').toString(),
    );
  }
}

class DouyinCaptureBridge {
  final MethodChannel _channel;
  final DouyinCaptureStore _store;
  final PlatformAuthStore _authStore;

  DouyinCaptureBridge({
    MethodChannel? channel,
    DouyinCaptureStore? store,
    PlatformAuthStore? authStore,
  })  : _channel = channel ?? const MethodChannel(kDouyinCaptureChannelName),
        _store = store ?? DouyinCaptureStore(),
        _authStore = authStore ?? PlatformAuthStore();

  /// 注册原生实时唤醒与自动巡检进度回调
  void setNativeEventHandlers({
    VoidCallback? onPendingAvailable,
    void Function(DouyinAutoSyncProgress progress)? onAutoSyncStateChanged,
  }) {
    if (onPendingAvailable == null && onAutoSyncStateChanged == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onPendingCapturesAvailable') {
        onPendingAvailable?.call();
      } else if (call.method == 'onAutoSyncStateChanged') {
        final args = call.arguments;
        if (args is Map) {
          onAutoSyncStateChanged?.call(DouyinAutoSyncProgress.fromMap(args));
        }
      }
    });
  }

  /// 兼容旧调用入口：仅注册队列唤醒回调
  void setPendingAvailableHandler(VoidCallback? onAvailable) {
    setNativeEventHandlers(onPendingAvailable: onAvailable);
  }

  /// 查询 Android 无障碍、通知监听与悬浮窗授权状态
  Future<DouyinNativePermissions> getPermissionsStatus() async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return const DouyinNativePermissions();
    }
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getPermissionsStatus',
      );
      if (raw == null) return const DouyinNativePermissions();
      return DouyinNativePermissions(
        accessibilityEnabled: raw['accessibilityEnabled'] == true,
        notificationListenerEnabled: raw['notificationListenerEnabled'] == true,
        overlayEnabled: raw['overlayEnabled'] == true,
        pendingCount: (raw['pendingCount'] as num?)?.toInt() ?? 0,
      );
    } catch (e) {
      debugPrint('[DouyinBridge] getPermissionsStatus unavailable: ${e.runtimeType}');
      return const DouyinNativePermissions();
    }
  }

  /// 将 Flutter 侧用户开关同步给原生无障碍/通知服务
  Future<void> syncConfigToNative() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<bool>('updateCaptureConfig', {
        'autoSilent': _store.silentAccessibilityCapture,
        'floatingBall': _store.floatingBallEnabled,
        'notificationCapture': _store.notificationCaptureEnabled,
      });
    } catch (e) {
      debugPrint('[DouyinBridge] syncConfigToNative failed: ${e.runtimeType}');
    }
  }

  Future<void> openAccessibilitySettings() async {
    try {
      await _channel.invokeMethod<bool>('openAccessibilitySettings');
    } catch (_) {}
  }

  Future<void> openNotificationListenerSettings() async {
    try {
      await _channel.invokeMethod<bool>('openNotificationListenerSettings');
    } catch (_) {}
  }

  Future<void> openOverlaySettings() async {
    try {
      await _channel.invokeMethod<bool>('openOverlaySettings');
    } catch (_) {}
  }

  Future<bool> openDouyinApp() async {
    try {
      return await _channel.invokeMethod<bool>('openDouyinApp') == true;
    } catch (_) {
      return false;
    }
  }

  /// 启动原生无障碍「一键自动同步抖音订单」
  Future<DouyinAutoSyncStartResult> startAutoSync() async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return const DouyinAutoSyncStartResult(
        started: false,
        reason: 'unsupported_platform',
      );
    }
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('startAutoSync');
      if (raw == null) {
        return const DouyinAutoSyncStartResult(started: false, reason: 'unavailable');
      }
      return DouyinAutoSyncStartResult(
        started: raw['started'] == true,
        reason: (raw['reason'] ?? '').toString(),
        targetPackage: (raw['targetPackage'] ?? '').toString(),
      );
    } catch (e) {
      debugPrint('[DouyinBridge] startAutoSync failed: ${e.runtimeType}');
      return const DouyinAutoSyncStartResult(started: false, reason: 'error');
    }
  }

  Future<bool> stopAutoSync() async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await _channel.invokeMethod<bool>('stopAutoSync') == true;
    } catch (_) {
      return false;
    }
  }

  Future<DouyinAutoSyncProgress> getAutoSyncState() async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return const DouyinAutoSyncProgress();
    }
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('getAutoSyncState');
      if (raw == null) return const DouyinAutoSyncProgress();
      return DouyinAutoSyncProgress.fromMap(raw);
    } catch (_) {
      return const DouyinAutoSyncProgress();
    }
  }

  /// 排空原生队列并转换为可入库的 [Package] 列表
  Future<List<Package>> drainNativeCaptures({
    required List<Package> localPackages,
    DateTime? now,
  }) async {
    if (defaultTargetPlatform != TargetPlatform.android) return const [];
    String? rawJson;
    try {
      rawJson = await _channel.invokeMethod<String>('drainPendingCaptures');
    } catch (e) {
      debugPrint('[DouyinBridge] drainPendingCaptures failed: ${e.runtimeType}');
      return const [];
    }
    if (rawJson == null || rawJson.trim().isEmpty || rawJson == '[]') {
      return const [];
    }
    return parseNativeQueueJson(
      rawJson,
      localPackages: localPackages,
      now: now,
    );
  }

  /// 纯解析逻辑（公开给单测验证原生队列 JSON → Package 转换与非抖音短信隔离）
  @visibleForTesting
  Future<List<Package>> parseNativeQueueJson(
    String rawJson, {
    required List<Package> localPackages,
    DateTime? now,
  }) async {
    final result = <Package>[];
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! List) return const [];

      for (final item in decoded) {
        if (item is! Map) continue;
        final source = (item['source'] ?? '').toString();
        final text = (item['text'] ?? '').toString();
        final rawLines = item['lines'];
        final lines = <String>[
          if (rawLines is List)
            for (final l in rawLines)
              if (l != null && l.toString().trim().isNotEmpty) l.toString().trim(),
        ];

        final pkg = await _convertSingleEvent(
          source: source,
          lines: lines,
          text: text,
          localPackages: [...localPackages, ...result],
          now: now,
        );
        if (pkg != null) {
          result.add(pkg);
        }
      }
      if (result.isNotEmpty) {
        debugPrint('[DouyinBridge] drained ${result.length} captured package(s)');
      }
    } catch (e) {
      debugPrint('[DouyinBridge] parseNativeQueueJson failed: ${e.runtimeType}');
    }
    return result;
  }

  Future<Package?> _convertSingleEvent({
    required String source,
    required List<String> lines,
    required String text,
    required List<Package> localPackages,
    DateTime? now,
  }) async {
    if (source == 'accessibility_silent') {
      if (!DouyinScreenParser.isDouyinOrderOrLogisticsScreen(lines)) {
        return null;
      }
      final parsed = DouyinScreenParser.parseScreenLines(lines, now: now);
      if (!parsed.hasUsefulData) return null;
      await _rememberPhoneTail(parsed);
      return parsed.toPackage(now: now);
    }

    if (source == 'accessibility_manual' || source == 'accessibility_auto_sync') {
      final parsed = DouyinScreenParser.parseScreenLines(lines, now: now);
      if (!parsed.hasUsefulData) return null;
      await _rememberPhoneTail(parsed);
      return parsed.toPackage(now: now);
    }

    if (source == 'douyin_notification') {
      if (!DouyinScreenParser.isNotificationRelevant(text)) return null;
      final parsed = DouyinScreenParser.parseText(text, now: now);
      if (!parsed.hasUsefulData) return null;
      await _rememberPhoneTail(parsed);
      return parsed.toPackage(now: now);
    }

    if (source == 'pickup_notification') {
      // 通用取件码通知（丰巢/兔喜/菜鸟/短信）：
      // 仅用于为本地已存在的活跃包裹补全取件码与驿站名，不凭空伪造抖音新卡片。
      if (!DouyinScreenParser.isNotificationRelevant(text)) return null;
      final parsed = DouyinScreenParser.parseText(text, now: now);
      if (!parsed.hasPickupCode && !parsed.hasTracking) return null;
      await _rememberPhoneTail(parsed);

      final matched = _matchExistingForPickupNotice(parsed, localPackages);
      if (matched == null) return null;

      final code = parsed.pickupCode.isNotEmpty ? parsed.pickupCode : matched.pickupCode;
      final station = parsed.stationName.isNotEmpty
          ? parsed.stationName
          : (matched.stationName ?? '');
      return matched.copyWith(
        trackingNumber: parsed.hasTracking ? parsed.trackingNumber : matched.trackingNumber,
        courier: parsed.courier != CourierType.other ? parsed.courier : matched.courier,
        pickupCode: code,
        stationName: station.isNotEmpty ? station : matched.stationName,
        location: station.isNotEmpty ? station : matched.location,
        status: code.isNotEmpty ? PackageStatus.arrived : matched.status,
        urgency: code.isNotEmpty ? UrgencyLevel.urgent : matched.urgency,
        lastFetchedAt: now ?? DateTime.now(),
      );
    }

    return null;
  }

  Package? _matchExistingForPickupNotice(
    DouyinParsedCapture parsed,
    List<Package> localPackages,
  ) {
    final tn = parsed.trackingNumber.trim().toUpperCase();
    if (tn.isNotEmpty) {
      for (final p in localPackages) {
        if (p.trackingNumber.trim().toUpperCase() == tn) return p;
      }
      return null;
    }

    // 短信无单号、只有取件码时：仅当本地恰好只有一个未到站/缺码的抖音包裹且承运商不冲突时补码
    if (!parsed.hasPickupCode) return null;
    final candidates = localPackages.where((p) {
      if (p.platform != 'douyin' || p.status.isCompleted) return false;
      if (p.pickupCode.trim().isNotEmpty) return false;
      if (parsed.courier != CourierType.other &&
          p.effectiveCourier != CourierType.other &&
          p.effectiveCourier != parsed.courier) {
        return false;
      }
      return true;
    }).toList();
    return candidates.length == 1 ? candidates.single : null;
  }

  Future<void> _rememberPhoneTail(DouyinParsedCapture parsed) async {
    if (parsed.hasTracking && parsed.phoneLast4.length == 4) {
      await _store.setPhoneLast4(parsed.trackingNumber, parsed.phoneLast4);
    }
  }

  /// 前台切回时检测剪贴板中的未收录快递单号（零特殊权限）
  Future<DouyinClipboardCandidate?> checkClipboard({
    required List<Package> localPackages,
    Future<String?> Function()? readClipboard,
    DateTime? now,
  }) async {
    if (!_store.clipboardAutoDetect) return null;
    String? text;
    try {
      if (readClipboard != null) {
        text = await readClipboard();
      } else {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        text = data?.text;
      }
    } catch (_) {
      return null;
    }
    final trimmed = text?.trim() ?? '';
    if (trimmed.length < 10 || trimmed.length > 600) return null;

    final hash = stableHash32(trimmed);
    if (_store.isClipboardHashSeen(hash)) return null;

    final parsed = DouyinScreenParser.parseText(trimmed, now: now);
    if (!parsed.hasTracking) return null;

    final tn = parsed.trackingNumber.trim().toUpperCase();
    final alreadyTracked = localPackages.any(
      (p) => p.trackingNumber.trim().toUpperCase() == tn,
    );
    if (alreadyTracked) {
      await _store.markClipboardHashSeen(hash);
      return null;
    }
    if (_authStore.isBlacklisted(parsed.buildPackageId(), trackingNumber: tn)) {
      await _store.markClipboardHashSeen(hash);
      return null;
    }

    return DouyinClipboardCandidate(rawHash: hash, parsed: parsed);
  }
}
