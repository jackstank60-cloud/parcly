import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/engine/platform_auth_status.dart' show platformIssueKeyword;
import '../../platform/connectors/connector_manager.dart';
import '../../platform/storage/platform_auth_store.dart';
import '../constants/app_constants.dart';
import '../theme/glass_tokens.dart';
import '../theme/motion.dart';
import '../providers/douyin_capture_provider.dart';
import '../providers/platform_auth_status_provider.dart';
import '../screens/cainiao/cainiao_station_web_screen.dart';
import '../screens/douyin/douyin_config_sheet.dart';
import '../screens/login/platform_login_flow.dart';
import '../screens/pdd/pdd_web_screen.dart';

/// 首页顶部的平台登录状态条（P4 / P25 / P34，见 docs/pickup_app-界面.md）。
///
/// P34：整条 **铺满**（无右侧空白）；更透面洗 + 外暗内亮双折射边读成突起玻璃。
/// 芯片在条内均分横向空间（space-between / Expanded），不嵌套玻璃。
///
/// - 有平台需重登：淡红底，不能关；点那个平台直接进登录页。
/// - 全部正常：透明玻璃条 + 实心字芯片，不抢待取件的位置。
/// - 未绑定：灰色「去绑定」。
/// - 同步失败：橙色「失败」（受列宽限制，缩短自「同步失败」），点开可单平台重试；不跟「需重登」混。
/// - 同步中：圆点换成转圈，不响应点击。
class PlatformStatusBar extends ConsumerWidget {
  const PlatformStatusBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final syncing = ref.watch(syncStateProvider);
    final statuses = {
      for (final p in kPlatforms)
        p.id: ref.watch(platformAuthStatusProvider(p.id)),
    };
    final anyExpired = statuses.values.contains(
      PlatformAuthStatus.needsRelogin,
    );

    // 过期时外层填充仍用 urgentBg，单测 `barColor` 依赖这一语义色。
    final fill = anyExpired ? AppColors.urgentBg : GlassTokens.fillSoft;
    final radius = GlassTokens.radiusCapsuleAll;

    return RepaintBoundary(
      child: SizedBox(
        width: double.infinity,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: radius,
            boxShadow: anyExpired ? null : GlassTokens.softShadow,
          ),
          child: ClipRRect(
            borderRadius: radius,
            child: BackdropFilter(
              filter: ImageFilter.blur(
                sigmaX: GlassTokens.blurSigma,
                sigmaY: GlassTokens.blurSigma,
              ),
              child: Stack(
                children: [
                  if (!anyExpired)
                    const Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      height: 36,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: GlassTokens.specularHighlight,
                          ),
                        ),
                      ),
                    ),
                  // 外暗折射边
                  if (!anyExpired)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: radius,
                            border: Border.all(
                              color: GlassTokens.borderOuter,
                              width: 1.4,
                            ),
                          ),
                        ),
                      ),
                    ),
                  AnimatedContainer(
                    duration: Motion.of(
                      context,
                      const Duration(milliseconds: 200),
                    ),
                    width: double.infinity,
                    padding: EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: anyExpired ? 8 : 4,
                    ),
                    decoration: BoxDecoration(
                      color: fill,
                      borderRadius: radius,
                      border: Border.all(
                        color: anyExpired
                            ? AppColors.statusRejected.withValues(alpha: 0.22)
                            : GlassTokens.borderInner,
                        width: anyExpired ? 1 : 1.15,
                      ),
                    ),
                    child: Row(
                      children: [
                        for (final p in kPlatforms)
                          Expanded(
                            child: _PlatformChip(
                              info: p,
                              status: statuses[p.id]!,
                              syncing: syncing,
                              emphasized: anyExpired,
                            ),
                          ),
                        Expanded(
                          child: _DouyinPlatformChip(
                            syncing: syncing,
                            emphasized: anyExpired,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlatformChip extends ConsumerWidget {
  final PlatformInfo info;
  final PlatformAuthStatus status;
  final bool syncing;
  final bool emphasized;

  const _PlatformChip({
    required this.info,
    required this.status,
    required this.syncing,
    required this.emphasized,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final fontSize = emphasized ? 13.0 : 12.0;
    late final Widget dot;
    late final String label;
    late final Color textColor;

    switch (status) {
      case PlatformAuthStatus.needsRelogin:
        dot = _dot(AppColors.statusRejected);
        label = '${info.shortName} 需重登';
        textColor = AppColors.statusRejected;
      case PlatformAuthStatus.unbound:
        dot = Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: AppColors.textTertiary),
          ),
        );
        label = '${info.shortName} 去绑定';
        textColor = AppColors.textSecondary;
      case PlatformAuthStatus.syncFailed:
        dot = syncing
            ? const SizedBox(
                width: 10,
                height: 10,
                child: CircularProgressIndicator(
                  strokeWidth: 1.5,
                  color: AppColors.statusDelivering,
                ),
              )
            : _dot(AppColors.statusDelivering);
        label = '${info.shortName} 失败';
        textColor = AppColors.statusDelivering;
      case PlatformAuthStatus.ok:
        dot = syncing
            ? SizedBox(
                width: 10,
                height: 10,
                child: CircularProgressIndicator(
                  strokeWidth: 1.5,
                  color: info.brandColor,
                ),
              )
            // 正常用绿勾，不用品牌色：拼多多/京东的品牌红和「需重登」的红点太像。
            : const Icon(
                Icons.check_circle,
                size: 12,
                color: AppColors.statusPickedUp,
              );
        label = info.shortName;
        textColor = AppColors.textPrimary;
    }

    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true, // 不然读屏会把子 Text 再读一遍
      child: InkWell(
        borderRadius: AppRadius.xsAll,
        onTap: syncing ? null : () => _onTap(context, ref),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                dot,
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: fontSize,
                      color: textColor,
                      fontWeight: status == PlatformAuthStatus.needsRelogin
                          ? FontWeight.w600
                          : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _dot(Color c) => Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: c, shape: BoxShape.circle),
      );

  Future<void> _onTap(BuildContext context, WidgetRef ref) async {
    HapticFeedback.selectionClick();
    if (status == PlatformAuthStatus.ok ||
        status == PlatformAuthStatus.syncFailed) {
      _showPlatformSheet(context, ref);
      return;
    }
    final ok = await openPlatformLogin(
      context,
      ref,
      platform: info.id,
      displayName: info.displayName,
      brandColor: info.brandColor,
    );
    // openPlatformLogin 成功时一定已经开始同步这个平台，提示才说「正在同步」。
    if (ok && context.mounted && status == PlatformAuthStatus.needsRelogin) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${info.shortName}已重新登录，正在同步'),
          behavior: SnackBarBehavior.floating,
          persist: false,
        ),
      );
    }
  }

  static String? _issueForPlatform(String? liveIssue, String platformId) {
    if (liveIssue == null || liveIssue.trim().isEmpty) return null;
    final keyword = platformIssueKeyword(platformId);
    for (final seg in liveIssue.split(RegExp('[；;\n]'))) {
      final trimmed = seg.trim();
      if (trimmed.contains(keyword)) return trimmed;
    }
    return null;
  }

  void _showPlatformSheet(BuildContext context, WidgetRef ref) {
    final bound = PlatformAuthStore().getBoundTime(info.id);
    final manager = ref.read(connectorManagerProvider);
    final specificIssue = _issueForPlatform(manager.lastIssue, info.id);
    final messenger = ScaffoldMessenger.maybeOf(context);
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: AppColors.surface,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                info.displayName,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                [
                  status == PlatformAuthStatus.syncFailed
                      ? (specificIssue ?? '登录正常，上次同步出错了，已保留旧数据')
                      : '登录正常',
                  if (bound != null) '${_formatDate(bound)} 绑定',
                ].join(' · '),
                style: const TextStyle(
                  fontSize: 13,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  icon: const Icon(Icons.sync_rounded, size: 18),
                  label: const Text('立即同步这个平台'),
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    unawaited(
                      syncSinglePlatform(ref, info.id).then((_) {
                        final issue = _issueForPlatform(
                          manager.lastIssue,
                          info.id,
                        );
                        messenger?.hideCurrentSnackBar();
                        messenger?.showSnackBar(
                          SnackBar(
                            content: Text(issue ?? '${info.shortName}同步完成'),
                            behavior: SnackBarBehavior.floating,
                            duration: const Duration(seconds: 4),
                            persist: false,
                          ),
                        );
                      }),
                    );
                  },
                ),
              ),
              if (info.id == 'taobao') ...[
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                    label: const Text('打开菜鸟驿站 · 出示身份码'),
                    onPressed: () {
                      Navigator.pop(sheetContext);
                      CainiaoStationWebScreen.open(
                        context,
                        autoOpenIdentityCode: true,
                      );
                    },
                  ),
                ),
              ],
              if (info.id == 'pdd' && status == PlatformAuthStatus.syncFailed) ...[
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                    label: const Text('打开拼多多页面检查 / 完成验证'),
                    onPressed: () {
                      Navigator.pop(sheetContext);
                      PddWebScreen.open(
                        context,
                        url: 'https://mobile.yangkeduo.com/orders.html',
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  static String _formatDate(DateTime d) =>
      '${d.month}月${d.day}日 ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}

/// 首页状态条第 4 格：抖音商城端侧采集与运单追踪入口芯片
class _DouyinPlatformChip extends ConsumerWidget {
  final bool syncing;
  final bool emphasized;

  const _DouyinPlatformChip({
    required this.syncing,
    required this.emphasized,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final captureState = ref.watch(douyinCaptureProvider);
    final activeCount = ref.watch(activeDouyinPackageCountProvider);
    final fontSize = emphasized ? 13.0 : 12.0;

    final isActive = captureState.hasAnyActiveChannel || activeCount > 0;
    final showSpinner =
        captureState.autoSyncRunning || (syncing && activeCount > 0);

    final Widget dot;
    if (showSpinner) {
      dot = const SizedBox(
        width: 10,
        height: 10,
        child: CircularProgressIndicator(
          strokeWidth: 1.5,
          color: Color(0xFF161823),
        ),
      );
    } else if (captureState.autoSyncReady || activeCount > 0) {
      dot = const Icon(
        Icons.check_circle,
        size: 12,
        color: AppColors.statusPickedUp,
      );
    } else {
      dot = Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: AppColors.textTertiary),
        ),
      );
    }

    final label = isActive ? '抖音' : '抖音 去开启';
    final textColor = isActive ? AppColors.textPrimary : AppColors.textSecondary;

    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: InkWell(
        borderRadius: AppRadius.xsAll,
        onTap: syncing
            ? null
            : () {
                HapticFeedback.selectionClick();
                DouyinConfigSheet.show(context);
              },
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                dot,
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: fontSize,
                      color: textColor,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
