/// 淘宝内置菜鸟驿站页面（一键出示身份码 / 查询取件码）
///
/// 直接复用本机已绑定的淘宝登录 Cookie，在应用内打开手机淘宝「菜鸟驿站」官方 H5 模块：
/// - 站在驿站/扫码台前一键打开并自动定位「身份码」；
/// - 可直接在页面内使用「查询取件码」与查看全部待取包裹；
/// - 拦截 tbopen:// / taobao:// / cainiao:// 外跳，留在内置页面顺畅使用；
/// - 不把 WebView Cookie 回写覆盖本地凭据，避免风控下发删 Cookie 破坏主登录态。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../../platform/storage/platform_auth_store.dart';
import '../../../platform/webview/platform_cookie.dart';
import '../../../platform/webview/webview_release.dart';
import '../../constants/app_constants.dart';
import '../login/platform_login_flow.dart';

/// 手机淘宝官方「菜鸟驿站」H5 首页（含身份码、取件码查询与驿站待取列表）
const String kCainiaoStationHomeUrl =
    'https://pages-fast.m.taobao.com/wow/z/uniapp/1100333/last-mile-fe/m-end-school-tab/home';

/// 仅用于测试与脚本复用的「自动点击身份码」页面脚本
String buildCainiaoIdentityCodeClickScript() => '''
(function(){
  try {
    var exact = ['身份码', '出示身份码', '取件身份码', '我的身份码', '驿站身份码'];
    var els = document.querySelectorAll('a,button,div,span,p');
    for (var i = 0; i < els.length; i++) {
      var el = els[i];
      var t = (el.innerText || el.textContent || '').trim();
      if (!t || t.length > 10) continue;
      for (var j = 0; j < exact.length; j++) {
        if (t === exact[j]) {
          var rect = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
          if (rect && (rect.width <= 0 || rect.height <= 0)) continue;
          el.click();
          return 'clicked:' + t;
        }
      }
    }
    // 次级匹配：含「身份码」的短按钮（如 "扫身份码取件"）
    for (var k = 0; k < els.length; k++) {
      var el2 = els[k];
      var t2 = (el2.innerText || el2.textContent || '').trim();
      if (!t2 || t2.length > 10) continue;
      if (t2.indexOf('身份码') !== -1) {
        var rect2 = el2.getBoundingClientRect ? el2.getBoundingClientRect() : null;
        if (rect2 && (rect2.width <= 0 || rect2.height <= 0)) continue;
        el2.click();
        return 'clicked:' + t2;
      }
    }
    var bodyText = document.body ? (document.body.innerText || '') : '';
    if (bodyText.indexOf('Session过期') !== -1 || bodyText.indexOf('您需要登录') !== -1) {
      return 'need_login';
    }
  } catch (e) {}
  return 'not_found';
})();
''';

class CainiaoStationWebScreen extends ConsumerStatefulWidget {
  /// 进入后是否自动尝试点击页面上的「身份码」按钮
  final bool autoOpenIdentityCode;

  const CainiaoStationWebScreen({
    super.key,
    this.autoOpenIdentityCode = true,
  });

  static Future<void> open(
    BuildContext context, {
    bool autoOpenIdentityCode = true,
  }) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => CainiaoStationWebScreen(
          autoOpenIdentityCode: autoOpenIdentityCode,
        ),
      ),
    );
  }

  @override
  ConsumerState<CainiaoStationWebScreen> createState() =>
      _CainiaoStationWebScreenState();
}

class _CainiaoStationWebScreenState
    extends ConsumerState<CainiaoStationWebScreen> {
  static const _ua =
      'Mozilla/5.0 (Linux; Android 14; 25102RKBEC Build/UP1A.231005.007) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

  static const _cookieDomains = [
    '.taobao.com',
    'h5api.m.taobao.com',
    'pages-fast.m.taobao.com',
    'main.m.taobao.com',
    '.cainiao.com',
    'page.cainiao.com',
  ];

  late final WebViewController _controller;
  int _loadingProgress = 0;
  bool _needsLogin = false;
  bool _didSilentWarmup = false;
  bool _autoClickedOnce = false;
  bool _autoClicking = false;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(_ua)
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (p) {
            if (mounted && _loadingProgress != p) {
              setState(() => _loadingProgress = p);
            }
          },
          onPageFinished: (url) async {
            if (!mounted || _disposed) return;
            setState(() => _loadingProgress = 100);
            final lower = url.toLowerCase();
            if (lower.contains('login.m.taobao.com') ||
                lower.contains('login.taobao.com')) {
              await _handleSessionExpiredOnPage();
              return;
            }
            if (widget.autoOpenIdentityCode && !_autoClickedOnce) {
              unawaited(_pollAndClickIdentityCode());
            }
          },
          onNavigationRequest: (request) {
            final lower = request.url.toLowerCase();
            if (lower.startsWith('http://') || lower.startsWith('https://')) {
              return NavigationDecision.navigate;
            }
            // 拦截 tbopen:// / taobao:// / cainiao:// / intent:// 外跳，留在内置页面
            debugPrint('[CainiaoWeb] Prevent external scheme: ${request.url}');
            return NavigationDecision.prevent;
          },
        ),
      );

    unawaited(_bootstrap());
  }

  Future<void> _bootstrap() async {
    final cookies = PlatformAuthStore().getCookies('taobao') ?? '';
    if (cookies.trim().isEmpty) {
      if (mounted) setState(() => _needsLogin = true);
      return;
    }
    await injectCookieString(cookies: cookies, domains: _cookieDomains);
    if (!mounted || _disposed) return;
    await _controller.loadRequest(Uri.parse(kCainiaoStationHomeUrl));
  }

  Future<void> _handleSessionExpiredOnPage() async {
    if (!_didSilentWarmup) {
      _didSilentWarmup = true;
      // 与 TaobaoH5Connector 相同的单次静默预热握手
      await _controller.loadRequest(Uri.parse('https://main.m.taobao.com/'));
      await Future.delayed(const Duration(milliseconds: 900));
      if (!mounted || _disposed) return;
      await _controller.loadRequest(Uri.parse(kCainiaoStationHomeUrl));
      return;
    }
    if (mounted) setState(() => _needsLogin = true);
  }

  Future<void> _pollAndClickIdentityCode({bool manual = false}) async {
    if (_autoClicking || _disposed) return;
    _autoClicking = true;
    try {
      final deadline = DateTime.now().add(Duration(seconds: manual ? 2 : 5));
      while (DateTime.now().isBefore(deadline) && mounted && !_disposed) {
        final raw = await _runClickScript();
        if (raw.startsWith('clicked:')) {
          _autoClickedOnce = true;
          return;
        }
        if (raw == 'need_login') {
          await _handleSessionExpiredOnPage();
          return;
        }
        await Future.delayed(const Duration(milliseconds: 280));
      }
      if (manual && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('未在当前页面找到「身份码」按钮，可直接在页面内点击或先回驿站首页'),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 3),
          ),
        );
      }
    } finally {
      _autoClicking = false;
    }
  }

  Future<String> _runClickScript() async {
    try {
      final res = await _controller.runJavaScriptReturningResult(
        buildCainiaoIdentityCodeClickScript(),
      );
      var s = res.toString();
      if (s.startsWith('"') && s.endsWith('"')) {
        try {
          final decoded = jsonDecode(s);
          if (decoded is String) s = decoded;
        } catch (_) {}
      }
      return s;
    } catch (_) {
      return 'error';
    }
  }

  Future<void> _reloginTaobao() async {
    final ok = await openPlatformLogin(
      context,
      ref,
      platform: 'taobao',
      displayName: '淘宝 / 天猫',
      brandColor: const Color(0xFFFF5000),
    );
    if (!ok || !mounted || _disposed) return;
    setState(() {
      _needsLogin = false;
      _didSilentWarmup = false;
      _autoClickedOnce = false;
    });
    await _bootstrap();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(parkWebView(_controller));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.surface,
      appBar: AppBar(
        backgroundColor: AppColors.surface,
        surfaceTintColor: Colors.transparent,
        title: const Text(
          '菜鸟驿站 · 身份码',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        actions: [
          TextButton.icon(
            onPressed: _needsLogin
                ? null
                : () {
                    HapticFeedback.selectionClick();
                    unawaited(_pollAndClickIdentityCode(manual: true));
                  },
            icon: const Icon(Icons.qr_code_2_rounded, size: 18),
            label: const Text('身份码'),
          ),
          IconButton(
            tooltip: '回到驿站首页',
            icon: const Icon(Icons.home_outlined, size: 20),
            onPressed: _needsLogin
                ? null
                : () {
                    HapticFeedback.selectionClick();
                    _autoClickedOnce = true;
                    _controller.loadRequest(Uri.parse(kCainiaoStationHomeUrl));
                  },
          ),
          IconButton(
            tooltip: '刷新页面',
            icon: const Icon(Icons.refresh_rounded, size: 20),
            onPressed: () {
              HapticFeedback.selectionClick();
              if (_needsLogin) {
                unawaited(_bootstrap());
              } else {
                _controller.reload();
              }
            },
          ),
        ],
        bottom: _loadingProgress > 0 && _loadingProgress < 100
            ? PreferredSize(
                preferredSize: const Size.fromHeight(2),
                child: LinearProgressIndicator(
                  value: _loadingProgress / 100.0,
                  minHeight: 2,
                  color: const Color(0xFF1677FF),
                  backgroundColor: Colors.transparent,
                ),
              )
            : null,
      ),
      body: _needsLogin
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.xxl),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.qr_code_2_rounded,
                      size: 56,
                      color: Color(0xFF1677FF),
                    ),
                    const SizedBox(height: AppSpacing.md),
                    const Text(
                      '需要淘宝登录态以打开菜鸟驿站',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    const Text(
                      '绑定或刷新淘宝登录后，即可在这里一键出示菜鸟身份码与查询取件码',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: AppColors.textSecondary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xl),
                    FilledButton.icon(
                      onPressed: _reloginTaobao,
                      icon: const Icon(Icons.login_rounded, size: 18),
                      label: const Text('登录淘宝账号'),
                    ),
                  ],
                ),
              ),
            )
          : WebViewWidget(controller: _controller),
    );
  }
}
