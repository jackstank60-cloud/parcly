/// 抖音商城持续物流追踪连接器
///
/// 抖音未开放 C 端买家网页版订单列表，本连接器负责「端侧入库后的持续物流同步」：
/// 1) 排空原生端侧捕获队列（无障碍订单/物流页识别、抖音通知、取件码通知），即时产出抖音包裹；
/// 2) 对本地全部未完结且拥有有效运单号的 `platform == 'douyin'` 包裹，按双通道自动刷新轨迹与状态：
///    - 优先通道 A（已绑淘宝且未过期）：纯 HTTP 调用菜鸟 MTOP 单号详情接口（直取在途轨迹与驿站取件码）；
///    - 通用通道 B（免登录兜底）：离屏 WebView 加载快递100 H5 结果页，经 XHR/fetch Hook + DOM 兜底解析轨迹，
///      结束后通过 `parkWebView` 彻底释放，不泄漏原生 WebView。
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../../core/engine/logistics_status_engine.dart';
import '../../core/engine/package_identity.dart';
import '../../core/engine/timeline_merge.dart';
import '../../core/models/package.dart';
import '../../core/models/package_status.dart';
import '../../core/parser/kuaidi_trace_parser.dart';
import '../douyin/douyin_capture_bridge.dart';
import '../storage/douyin_capture_store.dart';
import '../storage/platform_auth_store.dart';
import '../webview/webview_release.dart';
import 'platform_connector.dart';
import 'sync_optimizer.dart';

void _logDy(String msg) {
  debugPrint(msg);
}

class DouyinConnector implements PlatformConnector {
  final PlatformAuthStore _authStore;
  final DouyinCaptureStore _captureStore;
  final DouyinCaptureBridge _captureBridge;
  final List<Package> Function()? _getLocalPackages;
  final bool Function()? _shouldForceRefetch;

  /// 单测注入：替代真实网络/WebView 查件，便于离线覆盖合并与降级逻辑
  final Future<KuaidiTraceResult?> Function(String trackingNumber, {String? phoneLast4})?
      _traceFetcherOverride;

  static const _mtopAppKey = '12574478';
  static const _ua =
      'Mozilla/5.0 (Linux; Android 14; 25102RKBEC Build/UP1A.231005.007) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';
  static const _hookChannel = MethodChannel('com.example.pickup_app/webview_hook');

  static final RegExp _mtopTkExtractReg = RegExp(r'_m_h5_tk=([^;]+)');
  static final RegExp _mtopTkEncExtractReg = RegExp(r'_m_h5_tk_enc=([^;]+)');
  static final RegExp _mtopTkHasReg = RegExp(r'(^|;\s*)_m_h5_tk=');
  static final RegExp _mtopTkReplaceReg = RegExp(r'(^|;\s*)_m_h5_tk=[^;]*');
  static final RegExp _mtopTkEncReplaceReg = RegExp(r'(^|;\s*)_m_h5_tk_enc=[^;]*');

  bool _cancelled = false;
  String? _lastIssue;
  bool _lastSyncSucceeded = false;
  int _captureGeneration = 0;

  DouyinConnector({
    PlatformAuthStore? authStore,
    DouyinCaptureStore? captureStore,
    DouyinCaptureBridge? captureBridge,
    List<Package> Function()? getLocalPackages,
    bool Function()? shouldForceRefetch,
    Future<KuaidiTraceResult?> Function(String trackingNumber, {String? phoneLast4})?
        traceFetcherOverride,
  })  : _authStore = authStore ?? PlatformAuthStore(),
        _captureStore = captureStore ?? DouyinCaptureStore(),
        _captureBridge = captureBridge ??
            DouyinCaptureBridge(
              store: captureStore,
              authStore: authStore,
            ),
        _getLocalPackages = getLocalPackages,
        _shouldForceRefetch = shouldForceRefetch,
        _traceFetcherOverride = traceFetcherOverride;

  @override
  String get platformId => 'douyin';

  @override
  String get displayName => '抖音商城';

  @override
  String? get lastIssue => _lastIssue;

  @override
  bool get lastSyncSucceeded => _lastSyncSucceeded;

  @override
  void clearLastIssue() {
    _lastIssue = null;
  }

  @override
  Future<void> cancelSync() async {
    _cancelled = true;
    _captureGeneration++;
  }

  @override
  Future<bool> isAuthenticated() async {
    final local = _getLocalPackages?.call() ?? const <Package>[];
    final hasActiveDouyin = local.any(
      (p) => p.platform == 'douyin' && !p.status.isCompleted,
    );
    if (hasActiveDouyin) return true;
    final perms = await _captureBridge.getPermissionsStatus();
    return perms.pendingCount > 0;
  }

  @override
  Stream<Package> streamSync() async* {
    _cancelled = false;
    _lastIssue = null;
    _lastSyncSucceeded = false;

    final localBefore = _getLocalPackages?.call() ?? const <Package>[];
    final force = _shouldForceRefetch?.call() ?? false;

    // 阶段 1：排空原生端侧采集队列（无障碍静默抓单 / 悬浮球 / 通知栏）
    final drained = await _captureBridge.drainNativeCaptures(
      localPackages: localBefore,
    );
    for (final p in drained) {
      if (_cancelled) return;
      yield p;
    }

    // 合并最新本地抖音包裹（去重）
    final byId = <String, Package>{};
    for (final p in localBefore) {
      if (p.platform == 'douyin') byId[p.id] = p;
    }
    for (final p in drained) {
      if (p.platform == 'douyin') byId[p.id] = p;
    }

    final activeDouyin = byId.values.where((p) {
      if (p.status.isCompleted) return false;
      final tn = p.trackingNumber.trim();
      return tn.length >= 10 && !isMaskedTrackingNumber(tn);
    }).toList();

    if (activeDouyin.isEmpty) {
      _lastSyncSucceeded = !_cancelled;
      return;
    }

    final needFetch = <Package>[];
    for (final pkg in activeDouyin) {
      final skip = SyncOptimizer.shouldSkipDetailFetch(
        localPackage: pkg,
        recentThreshold: const Duration(minutes: 30),
        force: force,
      );
      if (!skip) needFetch.add(pkg);
    }

    _logDy('[Douyin] active=${activeDouyin.length}, needFetch=${needFetch.length}');
    if (needFetch.isEmpty) {
      _lastSyncSucceeded = !_cancelled;
      return;
    }

    // 控制单轮总预算 14s，留足裕量低于 ConnectorManager 的 20s 单腿硬超时
    final deadline = DateTime.now().add(const Duration(seconds: 14));
    final client = http.Client();
    var queried = 0;
    var updatedCount = 0;

    try {
      for (final pkg in needFetch) {
        if (_cancelled) return;
        if (!DateTime.now().isBefore(deadline)) {
          _logDy('[Douyin] sync budget reached after $queried package(s)');
          break;
        }
        queried++;
        final tn = pkg.trackingNumber.trim().toUpperCase();
        final phoneLast4 = _captureStore.getPhoneLast4(tn);

        KuaidiTraceResult? trace;
        if (_traceFetcherOverride != null) {
          trace = await _traceFetcherOverride(tn, phoneLast4: phoneLast4);
        } else {
          // 通道 A：已绑淘宝且未过期时优先纯 HTTP 查菜鸟单号详情（快且可拿货架码）
          trace = await _queryViaCainiaoMtop(client, tn);
          // 通道 B：菜鸟未命中或无轨迹时，降级至免登录快递100 H5 离屏查询
          if (!_cancelled &&
              DateTime.now().isBefore(deadline) &&
              (trace == null || trace.timelineNodes.isEmpty)) {
            final fallback = await _queryViaKuaidi100WebView(
              tn,
              phoneLast4: phoneLast4,
            );
            if (fallback != null) {
              trace = _combineTraces(primary: trace, fallback: fallback);
            }
          }
        }

        if (_cancelled || trace == null) continue;

        final updated = _mergeTraceIntoPackage(pkg, trace);
        updatedCount++;
        yield updated;
      }

      _logDy('[Douyin] queried=$queried updated=$updatedCount');
      if (!_cancelled) {
        _lastSyncSucceeded = true;
      }
    } catch (e) {
      _logDy('[Douyin] streamSync failed: ${e.runtimeType}');
      _lastIssue = '抖音商城物流查询暂时异常，已保留本地包裹数据';
    } finally {
      client.close();
    }
  }

  KuaidiTraceResult _combineTraces({
    required KuaidiTraceResult? primary,
    required KuaidiTraceResult fallback,
  }) {
    if (primary == null) return fallback;
    final pickupCode = primary.pickupCode.isNotEmpty
        ? primary.pickupCode
        : fallback.pickupCode;
    final station = primary.stationName.isNotEmpty
        ? primary.stationName
        : fallback.stationName;
    final nodes = fallback.timelineNodes.isNotEmpty
        ? fallback.timelineNodes
        : primary.timelineNodes;
    final derived = LogisticsStatusEngine.derive(
      events: nodes,
      isOrderSigned: primary.derivedStatus == PackageStatus.pickedUp ||
          fallback.derivedStatus == PackageStatus.pickedUp,
      pickupCode: pickupCode,
    );
    return KuaidiTraceResult(
      trackingNumber: fallback.trackingNumber,
      courier: fallback.courier != CourierType.other ? fallback.courier : primary.courier,
      pickupCode: pickupCode,
      stationName: station,
      location: station,
      timelineNodes: nodes,
      derivedStatus: derived.status,
      latestDescription: nodes.isNotEmpty
          ? (nodes.first['text'] ?? '')
          : fallback.latestDescription,
    );
  }

  Package _mergeTraceIntoPackage(Package existing, KuaidiTraceResult trace) {
    final incomingJson = trace.timelineNodes.isNotEmpty
        ? jsonEncode(trace.timelineNodes)
        : null;
    final mergedTimeline = mergeTimelineJson(existing.rawTimelineJson, incomingJson);
    final nextCode = trace.pickupCode.trim().isNotEmpty
        ? trace.pickupCode.trim()
        : existing.pickupCode;
    final nextStation = trace.stationName.trim().isNotEmpty
        ? trace.stationName.trim()
        : (existing.stationName ?? '');

    final mergedNodes = existing.copyWith(rawTimelineJson: mergedTimeline).parsedTimeline;
    final derived = LogisticsStatusEngine.derive(
      events: mergedNodes,
      isOrderSigned: trace.derivedStatus == PackageStatus.pickedUp,
      pickupCode: nextCode,
    );

    final nextStatus = isUserHandledPickup(existing) ? existing.status : derived.status;
    final nextDesc = trace.latestDescription.isNotEmpty
        ? trace.latestDescription
        : existing.description;

    return existing.copyWith(
      courier: trace.courier != CourierType.other ? trace.courier : existing.courier,
      pickupCode: nextCode,
      stationName: nextStation.isNotEmpty ? nextStation : existing.stationName,
      location: nextStation.isNotEmpty ? nextStation : existing.location,
      description: nextDesc,
      status: nextStatus,
      urgency: LogisticsStatusEngine.urgencyFor(
        status: nextStatus,
        pickupCode: nextCode,
      ),
      rawTimelineJson: mergedTimeline,
      lastFetchedAt: DateTime.now(),
      platform: 'douyin',
    );
  }

  /// 通道 A：复用已绑定的淘宝 Cookie 调用菜鸟单号详情 MTOP 接口（纯 HTTP，极快）
  Future<KuaidiTraceResult?> _queryViaCainiaoMtop(
    http.Client client,
    String mailNo,
  ) async {
    if (!_authStore.isBound('taobao') || _authStore.isExpired('taobao')) {
      return null;
    }
    var cookieStr = _authStore.getCookies('taobao') ?? '';
    if (cookieStr.trim().isEmpty) return null;

    const api = 'mtop.cnwireless.cnlogisticdetailservice.wapquerylogisticpackagebymailno';
    final dataRaw = jsonEncode({'mailNo': mailNo});

    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        if (_cancelled) return null;
        final tokenMatch = _mtopTkExtractReg.firstMatch(cookieStr);
        final token = tokenMatch?.group(1)?.split('_').first ?? '';
        final t = DateTime.now().millisecondsSinceEpoch.toString();
        final sign = md5.convert(utf8.encode('$token&$t&$_mtopAppKey&$dataRaw')).toString();
        final url =
            'https://h5api.m.taobao.com/h5/$api/1.0/?jsv=2.3.18&appKey=$_mtopAppKey'
            '&t=$t&sign=$sign&type=jsonp&dataType=jsonp&data=${Uri.encodeComponent(dataRaw)}';

        final resp = await client.get(
          Uri.parse(url),
          headers: {
            'User-Agent': _ua,
            'Origin': 'https://h5.m.taobao.com',
            'Referer': 'https://h5.m.taobao.com/',
            'Cookie': cookieStr,
          },
        ).timeout(const Duration(seconds: 5));

        final setCookies = resp.headers['set-cookie'] ?? '';
        final newTk = _mtopTkExtractReg.firstMatch(setCookies)?.group(1);
        final newTkEnc = _mtopTkEncExtractReg.firstMatch(setCookies)?.group(1);
        if (newTk != null || newTkEnc != null) {
          if (newTk != null) {
            cookieStr = cookieStr.contains(_mtopTkHasReg)
                ? cookieStr.replaceAllMapped(
                    _mtopTkReplaceReg,
                    (m) => '${m[1]}_m_h5_tk=$newTk',
                  )
                : '$cookieStr; _m_h5_tk=$newTk';
          }
          if (newTkEnc != null) {
            cookieStr = cookieStr.contains('_m_h5_tk_enc=')
                ? cookieStr.replaceAllMapped(
                    _mtopTkEncReplaceReg,
                    (m) => '${m[1]}_m_h5_tk_enc=$newTkEnc',
                  )
                : '$cookieStr; _m_h5_tk_enc=$newTkEnc';
          }
          await _authStore.updateCookieTokenFields(
            'taobao',
            token: newTk,
            tokenEnc: newTkEnc,
          );
        }

        final body = resp.body;
        if (body.contains('FAIL_SYS_TOKEN_EMPTY') ||
            body.contains('FAIL_SYS_TOKEN_EXPIRED')) {
          continue;
        }
        return KuaidiTraceParser.parseCainiaoMailNoJson(
          body,
          trackingNumber: mailNo,
        );
      }
    } catch (e) {
      _logDy('[Douyin] cainiao query failed: ${e.runtimeType}');
    }
    return null;
  }

  /// 通道 B：免登录通用快递100 H5 离屏查询（XHR/fetch Hook + DOM 兜底，用完立即释放）
  Future<KuaidiTraceResult?> _queryViaKuaidi100WebView(
    String trackingNumber, {
    String? phoneLast4,
  }) async {
    if (_cancelled) return null;
    final gen = ++_captureGeneration;
    final captured = <String>[];
    final completer = Completer<void>();
    WebViewController? controller;

    try {
      controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setUserAgent(_ua)
        ..addJavaScriptChannel(
          'KuaidiBridge',
          onMessageReceived: (JavaScriptMessage msg) {
            final raw = msg.message;
            final sep = raw.indexOf('|');
            if (sep <= 0) return;
            if (int.tryParse(raw.substring(0, sep)) != gen) return;
            final payload = raw.substring(sep + 1);
            if (payload.contains('"context"') || payload.contains('"ftime"')) {
              captured.add(payload);
              if (!completer.isCompleted) completer.complete();
            }
          },
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onNavigationRequest: (request) {
              final lower = request.url.toLowerCase();
              if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
                return NavigationDecision.prevent;
              }
              return NavigationDecision.navigate;
            },
          ),
        );

      final hookScript = _buildKuaidiHookScript(gen);
      if (defaultTargetPlatform == TargetPlatform.android &&
          controller.platform is AndroidWebViewController) {
        final androidCtrl = controller.platform as AndroidWebViewController;
        try {
          await _hookChannel.invokeMethod<bool>('installDocumentStartHook', {
            'identifier': androidCtrl.webViewIdentifier,
            'script': hookScript,
            'origins': const [
              'https://m.kuaidi100.com',
              'https://www.kuaidi100.com',
            ],
          });
        } catch (_) {}
      }

      final queryParams = <String, String>{
        'nu': trackingNumber,
        if (phoneLast4 != null && phoneLast4.length == 4) 'phone': phoneLast4,
      };
      final uri = Uri.https('m.kuaidi100.com', '/result.jsp', queryParams);
      await controller.loadRequest(uri);
      // 兼容不支持 document-start 的老 WebView，补注一次脚本
      try {
        await controller.runJavaScript(hookScript);
      } catch (_) {}

      try {
        await completer.future.timeout(const Duration(milliseconds: 4500));
      } on TimeoutException {
        // 超时后走 DOM 兜底解析
      }

      if (_cancelled) return null;

      for (final rawJson in captured) {
        final hit = KuaidiTraceParser.parseKuaidi100Json(
          rawJson,
          trackingNumber: trackingNumber,
        );
        if (hit != null && hit.timelineNodes.isNotEmpty) {
          return hit;
        }
      }

      // DOM 兜底读取
      try {
        final domRaw = await controller.runJavaScriptReturningResult(
          '(function(){ return document.body ? document.body.innerText : ""; })()',
        );
        var domText = domRaw.toString();
        if (domText.startsWith('"') && domText.endsWith('"')) {
          final decoded = jsonDecode(domText);
          if (decoded is String) domText = decoded;
        }
        return KuaidiTraceParser.parseKuaidi100DomText(
          domText,
          trackingNumber: trackingNumber,
        );
      } catch (_) {
        return null;
      }
    } catch (e) {
      _logDy('[Douyin] kuaidi100 webview query failed: ${e.runtimeType}');
      return null;
    } finally {
      await parkWebView(controller);
      controller = null;
    }
  }

  static String _buildKuaidiHookScript(int generation) => '''
(function() {
  if (window.__parcly_kd_hooked) return;
  window.__parcly_kd_hooked = true;
  function send(t) {
    try {
      if (t && (t.indexOf('"context"') !== -1 || t.indexOf('"ftime"') !== -1)) {
        KuaidiBridge.postMessage('$generation|' + t);
      }
    } catch(e) {}
  }
  if (window.fetch) {
    var origFetch = window.fetch;
    window.fetch = function() {
      return origFetch.apply(this, arguments).then(function(res) {
        try { res.clone().text().then(send); } catch(e) {}
        return res;
      });
    };
  }
  if (window.XMLHttpRequest) {
    var origSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.send = function() {
      this.addEventListener('load', function() {
        try { send(this.responseText || ''); } catch(e) {}
      });
      return origSend.apply(this, arguments);
    };
  }
})();
''';
}
