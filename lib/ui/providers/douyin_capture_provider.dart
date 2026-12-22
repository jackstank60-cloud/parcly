/// 抖音商城端侧采集状态与导入编排 Provider
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/package.dart';
import '../../core/models/package_status.dart';
import '../../core/parser/douyin_screen_parser.dart';
import '../../platform/connectors/connector_manager.dart';
import '../../platform/douyin/douyin_capture_bridge.dart';
import '../../platform/storage/douyin_capture_store.dart';
import 'package_provider.dart';

class DouyinCaptureState {
  final bool clipboardAutoDetect;
  final bool silentAccessibilityCapture;
  final bool floatingBallEnabled;
  final bool notificationCaptureEnabled;
  final DouyinNativePermissions permissions;
  final DouyinClipboardCandidate? clipboardCandidate;

  const DouyinCaptureState({
    this.clipboardAutoDetect = true,
    this.silentAccessibilityCapture = true,
    this.floatingBallEnabled = false,
    this.notificationCaptureEnabled = true,
    this.permissions = const DouyinNativePermissions(),
    this.clipboardCandidate,
  });

  /// 无障碍静默抓单是否处于实际生效状态（权限已授且开关开启）
  bool get accessibilityActive =>
      permissions.accessibilityEnabled &&
      (silentAccessibilityCapture || floatingBallEnabled);

  /// 通知栏捕获是否处于实际生效状态
  bool get notificationActive =>
      permissions.notificationListenerEnabled && notificationCaptureEnabled;

  /// 是否至少开启了一种自动捕获渠道（含免权限剪贴板检测）
  bool get hasAnyActiveChannel =>
      accessibilityActive || notificationActive || clipboardAutoDetect;

  /// 设置页卡片副标题：直观展示当前生效的采集渠道
  String get statusSummary {
    final active = <String>[];
    if (permissions.accessibilityEnabled && silentAccessibilityCapture) {
      active.add('订单页静默抓单');
    }
    if (permissions.accessibilityEnabled &&
        floatingBallEnabled &&
        permissions.overlayEnabled) {
      active.add('悬浮球抓单');
    }
    if (notificationActive) {
      active.add('通知栏监听');
    }
    if (clipboardAutoDetect) {
      active.add('剪贴板识别');
    }
    if (active.isEmpty) {
      return '未开启自动采集，可点击手动导入单号或开启静默抓单';
    }
    return '已开启：${active.join(' · ')}';
  }

  /// 设置页右侧短状态标签
  String get statusBadgeText {
    if (accessibilityActive) return '静默抓单中';
    if (notificationActive) return '通知监听中';
    if (clipboardAutoDetect) return '剪贴板可用';
    return '未开启';
  }

  DouyinCaptureState copyWith({
    bool? clipboardAutoDetect,
    bool? silentAccessibilityCapture,
    bool? floatingBallEnabled,
    bool? notificationCaptureEnabled,
    DouyinNativePermissions? permissions,
    DouyinClipboardCandidate? clipboardCandidate,
    bool clearClipboardCandidate = false,
  }) {
    return DouyinCaptureState(
      clipboardAutoDetect: clipboardAutoDetect ?? this.clipboardAutoDetect,
      silentAccessibilityCapture:
          silentAccessibilityCapture ?? this.silentAccessibilityCapture,
      floatingBallEnabled: floatingBallEnabled ?? this.floatingBallEnabled,
      notificationCaptureEnabled:
          notificationCaptureEnabled ?? this.notificationCaptureEnabled,
      permissions: permissions ?? this.permissions,
      clipboardCandidate: clearClipboardCandidate
          ? null
          : (clipboardCandidate ?? this.clipboardCandidate),
    );
  }
}

class DouyinCaptureNotifier extends StateNotifier<DouyinCaptureState> {
  final Ref _ref;
  final DouyinCaptureStore _store;
  final DouyinCaptureBridge _bridge;

  DouyinCaptureNotifier(
    this._ref, {
    DouyinCaptureStore? store,
    DouyinCaptureBridge? bridge,
  })  : _store = store ?? DouyinCaptureStore(),
        _bridge = bridge ?? DouyinCaptureBridge(store: store),
        super(
          DouyinCaptureState(
            clipboardAutoDetect: (store ?? DouyinCaptureStore()).clipboardAutoDetect,
            silentAccessibilityCapture:
                (store ?? DouyinCaptureStore()).silentAccessibilityCapture,
            floatingBallEnabled: (store ?? DouyinCaptureStore()).floatingBallEnabled,
            notificationCaptureEnabled:
                (store ?? DouyinCaptureStore()).notificationCaptureEnabled,
          ),
        );

  /// 绑定原生实时唤醒：在分屏/后台收到抖音无障碍或通知采集时立即消费入库
  void attachNativeListener() {
    _bridge.setPendingAvailableHandler(() {
      unawaited(drainNativeCaptures(triggerFollowupSync: true));
    });
  }

  void detachNativeListener() {
    _bridge.setPendingAvailableHandler(null);
  }

  Future<void> refreshPermissions() async {
    final perms = await _bridge.getPermissionsStatus();
    if (!mounted) return;
    state = state.copyWith(permissions: perms);
    await _bridge.syncConfigToNative();
  }

  /// 排空原生持久化队列并写入 [packageListProvider]
  Future<int> drainNativeCaptures({bool triggerFollowupSync = false}) async {
    final local = _ref.read(packageListProvider);
    final drained = await _bridge.drainNativeCaptures(localPackages: local);
    if (drained.isEmpty) return 0;

    final notifier = _ref.read(packageListProvider.notifier);
    var needsTraceSync = false;
    for (final pkg in drained) {
      notifier.addPackage(pkg);
      if (pkg.platform == 'douyin' &&
          pkg.trackingNumber.trim().length >= 10 &&
          (pkg.rawTimelineJson == null || pkg.rawTimelineJson!.isEmpty)) {
        needsTraceSync = true;
      }
    }

    if (triggerFollowupSync && needsTraceSync) {
      _syncDouyinOnly();
    }
    await refreshPermissions();
    return drained.length;
  }

  /// 前台切回时扫描剪贴板未收录快递单号
  Future<void> checkClipboard({
    Future<String?> Function()? readClipboard,
  }) async {
    if (!state.clipboardAutoDetect) {
      if (state.clipboardCandidate != null) {
        state = state.copyWith(clearClipboardCandidate: true);
      }
      return;
    }
    final local = _ref.read(packageListProvider);
    final candidate = await _bridge.checkClipboard(
      localPackages: local,
      readClipboard: readClipboard,
    );
    if (!mounted) return;
    state = state.copyWith(
      clipboardCandidate: candidate,
      clearClipboardCandidate: candidate == null,
    );
  }

  /// 确认将剪贴板候选单号加入抖音追踪
  Future<Package?> acceptClipboardCandidate() async {
    final cand = state.clipboardCandidate;
    if (cand == null) return null;

    await _store.markClipboardHashSeen(cand.rawHash);
    if (cand.parsed.hasTracking && cand.parsed.phoneLast4.length == 4) {
      await _store.setPhoneLast4(cand.parsed.trackingNumber, cand.parsed.phoneLast4);
    }

    final pkg = cand.parsed.toPackage();
    _ref.read(packageListProvider.notifier).addPackage(pkg);
    if (mounted) {
      state = state.copyWith(clearClipboardCandidate: true);
    }
    _syncDouyinOnly();
    return pkg;
  }

  /// 忽略当前剪贴板单号，不再重复提醒
  Future<void> dismissClipboardCandidate() async {
    final cand = state.clipboardCandidate;
    if (cand != null) {
      await _store.markClipboardHashSeen(cand.rawHash);
    }
    if (mounted) {
      state = state.copyWith(clearClipboardCandidate: true);
    }
  }

  /// 手动导入抖音单号或整段物流文本
  Future<Package?> importManualInput({
    required String rawInput,
    String goodsName = '',
    String phoneLast4 = '',
  }) async {
    final parsed = DouyinScreenParser.parseText(
      rawInput,
      allowBareUnknownCode: true,
    );
    if (!parsed.hasUsefulData) return null;

    final tail = phoneLast4.trim().isNotEmpty
        ? phoneLast4.trim()
        : parsed.phoneLast4;
    if (parsed.hasTracking && tail.length == 4) {
      await _store.setPhoneLast4(parsed.trackingNumber, tail);
    }

    var pkg = parsed.toPackage();
    final customGoods = goodsName.trim();
    if (customGoods.isNotEmpty) {
      pkg = pkg.copyWith(goodsName: customGoods);
    }

    _ref.read(packageListProvider.notifier).addPackage(pkg);
    if (pkg.trackingNumber.trim().length >= 10) {
      _syncDouyinOnly();
    }
    return pkg;
  }

  Future<void> setClipboardAutoDetect(bool value) async {
    await _store.setClipboardAutoDetect(value);
    if (!mounted) return;
    state = state.copyWith(
      clipboardAutoDetect: value,
      clearClipboardCandidate: !value,
    );
  }

  Future<void> setSilentAccessibilityCapture(bool value) async {
    await _store.setSilentAccessibilityCapture(value);
    if (!mounted) return;
    state = state.copyWith(silentAccessibilityCapture: value);
    await _bridge.syncConfigToNative();
  }

  Future<void> setFloatingBallEnabled(bool value) async {
    await _store.setFloatingBallEnabled(value);
    if (!mounted) return;
    state = state.copyWith(floatingBallEnabled: value);
    await _bridge.syncConfigToNative();
  }

  Future<void> setNotificationCaptureEnabled(bool value) async {
    await _store.setNotificationCaptureEnabled(value);
    if (!mounted) return;
    state = state.copyWith(notificationCaptureEnabled: value);
    await _bridge.syncConfigToNative();
  }

  Future<void> openAccessibilitySettings() => _bridge.openAccessibilitySettings();

  Future<void> openNotificationListenerSettings() =>
      _bridge.openNotificationListenerSettings();

  Future<void> openOverlaySettings() => _bridge.openOverlaySettings();

  Future<bool> openDouyinApp() => _bridge.openDouyinApp();

  void _syncDouyinOnly() {
    final manager = _ref.read(connectorManagerProvider);
    final connectors = manager.realConnectors
        .where((c) => c.platformId == 'douyin')
        .toList();
    if (connectors.isNotEmpty) {
      unawaited(manager.syncWithConnectors(connectors, force: true));
    }
  }
}

final douyinCaptureProvider =
    StateNotifierProvider<DouyinCaptureNotifier, DouyinCaptureState>((ref) {
  return DouyinCaptureNotifier(ref);
});

/// 当前在途/待取中的抖音包裹数量
final activeDouyinPackageCountProvider = Provider<int>((ref) {
  final list = ref.watch(packageListProvider);
  return list.where((p) => p.platform == 'douyin' && !p.status.isCompleted).length;
});
