/// 抖音商城端侧采集配置与辅助元数据持久化
///
/// 独立使用明文 Hive Box（`douyin_capture_box`），不改动既有 `HivePackage` 槽位：
/// - 剪贴板识别 / 无障碍静默抓单 / 手动悬浮球 / 通知监听开关；
/// - 运单号 → 手机后 4 位映射（供顺丰等承运商后台查轨迹使用）；
/// - 已处理/已忽略的剪贴板文本 FNV-1a 哈希环形表（避免反复弹窗打扰）。
library;

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

const String kDouyinCaptureBox = 'douyin_capture_box';

class DouyinCaptureStore {
  static const String _boxName = kDouyinCaptureBox;
  static const String _keyClipboard = 'clipboard_auto_detect';
  static const String _keyAutoSilent = 'auto_silent_accessibility';
  static const String _keyFloatingBall = 'floating_ball_enabled';
  static const String _keyNotification = 'notification_capture_enabled';
  static const String _keyPhoneLast4Map = 'phone_last4_map';
  static const String _keySeenClipboardHashes = 'seen_clipboard_hashes';
  static const int _maxSeenHashes = 50;

  Box? _box;

  /// 内存兜底（测试环境或 Hive 未打开时保证读写一致）
  static final Map<String, Object?> _memFallback = {};

  static Future<void> initialize() async {
    if (!Hive.isBoxOpen(_boxName)) {
      try {
        await Hive.openBox(_boxName);
      } catch (e) {
        debugPrint('[DouyinCaptureStore] open box failed: $e');
      }
    }
  }

  Box? get _safeBox {
    if (_box != null && _box!.isOpen) return _box;
    try {
      if (Hive.isBoxOpen(_boxName)) {
        _box = Hive.box(_boxName);
        return _box;
      }
    } catch (e) {
      debugPrint('[DouyinCaptureStore] safeBox: $e');
    }
    return null;
  }

  T _read<T>(String key, T defaultValue) {
    final box = _safeBox;
    final val = box != null ? box.get(key) : _memFallback[key];
    return val is T ? val : defaultValue;
  }

  Future<void> _write(String key, Object? value) async {
    _memFallback[key] = value;
    final box = _safeBox;
    if (box != null) {
      try {
        await box.put(key, value);
      } catch (e) {
        debugPrint('[DouyinCaptureStore] write failed: $e');
      }
    }
  }

  bool get clipboardAutoDetect => _read<bool>(_keyClipboard, true);

  bool get silentAccessibilityCapture => _read<bool>(_keyAutoSilent, true);

  bool get floatingBallEnabled => _read<bool>(_keyFloatingBall, false);

  bool get notificationCaptureEnabled => _read<bool>(_keyNotification, true);

  Future<void> setClipboardAutoDetect(bool value) => _write(_keyClipboard, value);

  Future<void> setSilentAccessibilityCapture(bool value) =>
      _write(_keyAutoSilent, value);

  Future<void> setFloatingBallEnabled(bool value) =>
      _write(_keyFloatingBall, value);

  Future<void> setNotificationCaptureEnabled(bool value) =>
      _write(_keyNotification, value);

  String? getPhoneLast4(String trackingNumber) {
    final key = trackingNumber.trim().toUpperCase();
    if (key.isEmpty) return null;
    final raw = _safeBox != null
        ? _safeBox!.get(_keyPhoneLast4Map)
        : _memFallback[_keyPhoneLast4Map];
    if (raw is Map) {
      final v = raw[key]?.toString().trim() ?? '';
      if (v.length == 4) return v;
    }
    return null;
  }

  Future<void> setPhoneLast4(String trackingNumber, String phoneLast4) async {
    final key = trackingNumber.trim().toUpperCase();
    final tail = phoneLast4.trim();
    if (key.isEmpty || tail.length != 4) return;
    final raw = _safeBox != null
        ? _safeBox!.get(_keyPhoneLast4Map)
        : _memFallback[_keyPhoneLast4Map];
    final next = <String, String>{};
    if (raw is Map) {
      for (final e in raw.entries) {
        next[e.key.toString()] = e.value.toString();
      }
    }
    next[key] = tail;
    await _write(_keyPhoneLast4Map, next);
  }

  bool isClipboardHashSeen(int hash) {
    final raw = _safeBox != null
        ? _safeBox!.get(_keySeenClipboardHashes)
        : _memFallback[_keySeenClipboardHashes];
    if (raw is List) {
      return raw.contains(hash);
    }
    return false;
  }

  Future<void> markClipboardHashSeen(int hash) async {
    final raw = _safeBox != null
        ? _safeBox!.get(_keySeenClipboardHashes)
        : _memFallback[_keySeenClipboardHashes];
    final list = <int>[
      if (raw is List)
        for (final item in raw)
          if (item is int) item,
    ];
    list.remove(hash);
    list.add(hash);
    if (list.length > _maxSeenHashes) {
      list.removeRange(0, list.length - _maxSeenHashes);
    }
    await _write(_keySeenClipboardHashes, list);
  }

  @visibleForTesting
  static void resetMemoryFallback() {
    _memFallback.clear();
  }
}
