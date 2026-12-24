/// 抖音商城自动抓取与配置面板
///
/// 主路径对齐拼多多/淘宝体验：
/// 1. 顶部主卡片：未授权时引导开启无障碍；已授权时提供「一键自动同步抖音订单」，
///    自动拉起抖音/抖音商城进入「我的订单 → 待收货」逐单抓取物流并自动切回 Parcly；
/// 2. 中间开关区：辅助静默识别、通知栏捕获、可选悬浮球与剪贴板识别；
/// 3. 底部折叠备用区：手动粘贴运单号 / 物流文本（默认收起，不抢主视图）。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/package.dart';
import '../../../core/parser/douyin_screen_parser.dart';
import '../../components/platform_meta.dart';
import '../../constants/app_constants.dart';
import '../../providers/douyin_capture_provider.dart';

class DouyinConfigSheet extends ConsumerStatefulWidget {
  const DouyinConfigSheet({super.key});

  static Future<void> show(BuildContext context) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      backgroundColor: AppColors.background,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => const DouyinConfigSheet(),
    );
  }

  @override
  ConsumerState<DouyinConfigSheet> createState() => _DouyinConfigSheetState();
}

class _DouyinConfigSheetState extends ConsumerState<DouyinConfigSheet>
    with WidgetsBindingObserver {
  final _trackingCtrl = TextEditingController();
  final _goodsCtrl = TextEditingController();
  final _phoneTailCtrl = TextEditingController();

  DouyinParsedCapture? _preview;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(douyinCaptureProvider.notifier).refreshPermissions();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _trackingCtrl.dispose();
    _goodsCtrl.dispose();
    _phoneTailCtrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从系统无障碍/通知授权页或抖音自动同步返回后立即刷新状态
    if (state == AppLifecycleState.resumed && mounted) {
      final notifier = ref.read(douyinCaptureProvider.notifier);
      notifier.refreshPermissions();
      notifier.drainNativeCaptures(triggerFollowupSync: true);
    }
  }

  void _onInputChanged(String value) {
    final parsed = DouyinScreenParser.parseText(
      value,
      allowBareUnknownCode: true,
    );
    setState(() {
      _preview = parsed.hasUsefulData ? parsed : null;
      if (_goodsCtrl.text.trim().isEmpty && parsed.goodsName.isNotEmpty) {
        _goodsCtrl.text = parsed.goodsName;
      }
      if (_phoneTailCtrl.text.trim().isEmpty && parsed.phoneLast4.length == 4) {
        _phoneTailCtrl.text = parsed.phoneLast4;
      }
    });
  }

  Future<void> _pasteFromClipboard() async {
    HapticFeedback.lightImpact();
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      if (!mounted) return;
      _showToast('剪贴板为空，请先在抖音物流页复制运单号');
      return;
    }
    _trackingCtrl.text = text;
    _onInputChanged(text);
  }

  Future<void> _submitManualImport() async {
    final raw = _trackingCtrl.text.trim();
    if (raw.isEmpty) return;
    setState(() => _submitting = true);
    try {
      final pkg = await ref.read(douyinCaptureProvider.notifier).importManualInput(
            rawInput: raw,
            goodsName: _goodsCtrl.text.trim(),
            phoneLast4: _phoneTailCtrl.text.trim(),
          );
      if (!mounted) return;
      if (pkg == null) {
        _showToast('未识别出有效快递单号或取件码，请检查输入内容');
        return;
      }
      _trackingCtrl.clear();
      _goodsCtrl.clear();
      _phoneTailCtrl.clear();
      setState(() => _preview = null);
      _showToast('已添加抖音包裹（${pkg.effectiveCourier.shortName}），正在刷新物流');
      Navigator.of(context).maybePop();
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _triggerAutoSync() async {
    HapticFeedback.mediumImpact();
    final notifier = ref.read(douyinCaptureProvider.notifier);
    final res = await notifier.startAutoSync();
    if (!mounted) return;
    if (res.started) {
      Navigator.of(context).maybePop();
      return;
    }
    switch (res.reason) {
      case 'accessibility_disabled':
        _showToast('请先开启「Parcly 抖音自动同步」无障碍服务');
        await notifier.openAccessibilitySettings();
      case 'service_starting':
        _showToast('无障碍服务正在启动，请稍等 2 秒再点一次，或在系统设置里重开一次开关');
      case 'not_installed':
        _showToast('未检测到本机安装抖音或抖音商城 App');
      default:
        _showToast('启动自动同步失败，请稍后重试');
    }
  }

  void _showToast(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(douyinCaptureProvider);
    final notifier = ref.read(douyinCaptureProvider.notifier);
    final activeCount = ref.watch(activeDouyinPackageCountProvider);
    final brandColor = platformBrandColor('douyin');
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildHeader(brandColor, activeCount, state),
            const SizedBox(height: 16),
            _buildAutoSyncHeroCard(brandColor, state, notifier),
            const SizedBox(height: 16),
            _buildAutomationSettingsCard(brandColor, state, notifier),
            const SizedBox(height: 14),
            _buildManualFallbackAccordion(brandColor),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(
    Color brandColor,
    int activeCount,
    DouyinCaptureState state,
  ) {
    return Row(
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: brandColor.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(platformIcon('douyin'), color: brandColor, size: 22),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Text(
                    '抖音商城',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: state.autoSyncReady
                          ? AppColors.statusPickedUp.withValues(alpha: 0.12)
                          : Colors.black.withValues(alpha: 0.06),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      state.statusBadgeText,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: state.autoSyncReady
                            ? AppColors.statusPickedUp
                            : AppColors.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                activeCount > 0
                    ? '当前追踪中 $activeCount 个抖音包裹 · 轨迹后台自动刷新'
                    : '复用本机已登录的抖音 App 自动抓单，不存密码、不互踢',
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildAutoSyncHeroCard(
    Color brandColor,
    DouyinCaptureState state,
    DouyinCaptureNotifier notifier,
  ) {
    final ready = state.autoSyncReady;
    final running = state.autoSyncRunning;

    return _SectionCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                ready ? Icons.auto_mode_rounded : Icons.verified_user_outlined,
                size: 18,
                color: ready ? AppColors.statusPickedUp : brandColor,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  ready ? '一键自动抓取抖音待收货包裹' : '开启一次授权，免手动贴单号',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            ready
                ? '点击下方按钮后，会自动打开抖音/抖音商城进入「我的订单 → 待收货」逐单读取物流并切回 Parcly；单号入库后后续物流自动在后台刷新。'
                : '抖音没有买家网页版，无法像拼多多/淘宝那样内嵌网页登录。开启 Android 无障碍后，可直接点一下自动进入本机已登录的抖音抓取全部待收货包裹。',
            style: const TextStyle(
              fontSize: 12.5,
              height: 1.45,
              color: AppColors.textSecondary,
            ),
          ),
          if (state.lastAutoSyncSummary.isNotEmpty && !running) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: AppColors.statusPickedUp.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '上次结果：${state.lastAutoSyncSummary}',
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.statusPickedUp,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
          const SizedBox(height: 14),
          if (!ready)
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('douyin_enable_accessibility_btn'),
                onPressed: () {
                  HapticFeedback.lightImpact();
                  notifier.openAccessibilitySettings();
                },
                icon: const Icon(Icons.accessibility_new_rounded, size: 18),
                label: const Text('去开启无障碍授权（自动抓取抖音订单）'),
                style: FilledButton.styleFrom(
                  backgroundColor: brandColor,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            )
          else if (running)
            Row(
              children: [
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 11,
                    ),
                    decoration: BoxDecoration(
                      color: brandColor.withValues(alpha: 0.07),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: brandColor,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            state.autoSyncStageText.isNotEmpty
                                ? state.autoSyncStageText
                                : '正在同步抖音订单…',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(
                  key: const ValueKey('douyin_stop_sync_btn'),
                  onPressed: () => notifier.stopAutoSync(),
                  style: FilledButton.styleFrom(
                    foregroundColor: AppColors.statusRejected,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                  ),
                  child: const Text('停止'),
                ),
              ],
            )
          else
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('douyin_auto_sync_btn'),
                onPressed: _triggerAutoSync,
                icon: const Icon(Icons.sync_rounded, size: 19),
                label: const Text('一键自动同步抖音订单'),
                style: FilledButton.styleFrom(
                  backgroundColor: brandColor,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          if (ready && !state.permissions.overlayEnabled) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                const Icon(
                  Icons.info_outline_rounded,
                  size: 14,
                  color: AppColors.textTertiary,
                ),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text(
                    '可选：授予悬浮窗权限后，同步期间会在屏幕上方显示进度与「停止」按钮',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: AppColors.textTertiary,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => notifier.openOverlaySettings(),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text('去开启', style: TextStyle(fontSize: 11.5)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAutomationSettingsCard(
    Color brandColor,
    DouyinCaptureState state,
    DouyinCaptureNotifier notifier,
  ) {
    final perms = state.permissions;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            '辅助自动采集设置',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: AppColors.textSecondary,
            ),
          ),
        ),
        _SectionCard(
          child: Column(
            children: [
              SwitchListTile(
                dense: true,
                title: const Text(
                  '浏览抖音订单页时顺手静默抓取',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  perms.accessibilityEnabled
                      ? '已授权无障碍 · 自己查看抖音物流页也会自动记录'
                      : '需先开启上方无障碍授权',
                  style: const TextStyle(fontSize: 11.5),
                ),
                value: state.silentAccessibilityCapture,
                onChanged: (v) => notifier.setSilentAccessibilityCapture(v),
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
              SwitchListTile(
                dense: true,
                title: const Text(
                  '通知栏捕获（发货提醒 & 驿站取件码）',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  perms.notificationListenerEnabled
                      ? '已授权通知使用权 · 自动补齐取件码'
                      : '未授权通知使用权，点击下方去开启',
                  style: const TextStyle(fontSize: 11.5),
                ),
                value: state.notificationCaptureEnabled,
                onChanged: (v) => notifier.setNotificationCaptureEnabled(v),
              ),
              if (!perms.notificationListenerEnabled)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed: () => notifier.openNotificationListenerSettings(),
                      icon: const Icon(Icons.notifications_active_outlined, size: 15),
                      label: const Text('去开启通知访问'),
                      style: TextButton.styleFrom(
                        foregroundColor: brandColor,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                  ),
                ),
              const Divider(height: 1, indent: 16, endIndent: 16),
              SwitchListTile(
                dense: true,
                title: const Text(
                  '抖音页右侧「抓」字悬浮球（可选）',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  perms.overlayEnabled
                      ? '仅在抖音前台显示，切离自动隐藏'
                      : '开启需授予悬浮窗权限',
                  style: const TextStyle(fontSize: 11.5),
                ),
                value: state.floatingBallEnabled,
                onChanged: (v) async {
                  await notifier.setFloatingBallEnabled(v);
                  if (v && !perms.overlayEnabled && mounted) {
                    await notifier.openOverlaySettings();
                  }
                },
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
              SwitchListTile(
                dense: true,
                title: const Text(
                  '剪贴板单号识别（备用）',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
                subtitle: const Text(
                  '切回 Parcly 时若剪贴板有新单号，弹出确认条',
                  style: TextStyle(fontSize: 11.5),
                ),
                value: state.clipboardAutoDetect,
                onChanged: (v) => notifier.setClipboardAutoDetect(v),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 手动导入收起为底部折叠备用区，不再喧宾夺主
  Widget _buildManualFallbackAccordion(Color brandColor) {
    final preview = _preview;
    return _SectionCard(
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          key: const ValueKey('douyin_manual_fallback_tile'),
          initiallyExpanded: false,
          tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
          childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
          leading: const Icon(
            Icons.edit_note_rounded,
            size: 20,
            color: AppColors.textSecondary,
          ),
          title: const Text(
            '备用：手动粘贴运单号 / 物流文本',
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: AppColors.textSecondary,
            ),
          ),
          subtitle: const Text(
            '顺丰需补 4 位手机尾号或单件临时补录时可用',
            style: TextStyle(fontSize: 11.5, color: AppColors.textTertiary),
          ),
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton.icon(
                  onPressed: _pasteFromClipboard,
                  icon: const Icon(Icons.content_paste_rounded, size: 15),
                  label: const Text('从剪贴板粘贴'),
                  style: TextButton.styleFrom(
                    foregroundColor: brandColor,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ],
            ),
            TextField(
              key: const ValueKey('douyin_tracking_input'),
              controller: _trackingCtrl,
              onChanged: _onInputChanged,
              maxLines: 3,
              minLines: 2,
              decoration: InputDecoration(
                hintText: '直接粘贴运单号，或整段复制抖音物流详情文本',
                hintStyle: const TextStyle(fontSize: 13),
                filled: true,
                fillColor: AppColors.background,
                contentPadding: const EdgeInsets.all(12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            if (preview != null) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: AppColors.statusPickedUp.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  _formatPreviewSummary(preview),
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.statusPickedUp,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    key: const ValueKey('douyin_goods_input'),
                    controller: _goodsCtrl,
                    decoration: InputDecoration(
                      hintText: '商品备注（可选）',
                      hintStyle: const TextStyle(fontSize: 12.5),
                      filled: true,
                      fillColor: AppColors.background,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: TextField(
                    key: const ValueKey('douyin_phone_tail_input'),
                    controller: _phoneTailCtrl,
                    keyboardType: TextInputType.number,
                    maxLength: 4,
                    decoration: InputDecoration(
                      counterText: '',
                      hintText: '手机后4位(顺丰)',
                      hintStyle: const TextStyle(fontSize: 12),
                      filled: true,
                      fillColor: AppColors.background,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('douyin_import_submit'),
                onPressed: _submitting || _trackingCtrl.text.trim().isEmpty
                    ? null
                    : _submitManualImport,
                icon: _submitting
                    ? const SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.add_box_outlined, size: 18),
                label: const Text('加入包裹列表并追踪物流'),
                style: FilledButton.styleFrom(
                  backgroundColor: brandColor,
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatPreviewSummary(DouyinParsedCapture p) {
    final parts = <String>[];
    if (p.courier != CourierType.other) {
      parts.add(p.courier.displayName);
    }
    if (p.hasTracking) {
      parts.add('单号 ${p.trackingNumber}');
    }
    if (p.hasPickupCode) {
      parts.add('取件码 ${p.pickupCode}');
    }
    if (p.stationName.isNotEmpty) {
      parts.add(p.stationName);
    }
    return '已识别：${parts.join(' · ')}';
  }
}

class _SectionCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;

  const _SectionCard({required this.child, this.padding});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: padding != null ? Padding(padding: padding!, child: child) : child,
    );
  }
}
