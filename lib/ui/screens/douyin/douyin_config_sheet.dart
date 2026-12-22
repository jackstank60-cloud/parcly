/// 抖音商城来源配置与单号快速导入面板
///
/// 抖音未开放 C 端网页版订单中心，本面板提供三合一入口：
/// 1. 零权限手动/粘贴单号导入（立即接入 DouyinConnector 自动追物流）；
/// 2. 剪贴板单号自动识别开关；
/// 3. Android 无障碍「订单/物流页静默抓单」（可选手动悬浮球）与通知栏监听引导配置。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/package.dart';
import '../../../core/parser/douyin_screen_parser.dart';
import '../../components/platform_meta.dart';
import '../../constants/app_constants.dart';
import '../../providers/douyin_capture_provider.dart';
import '../login/platform_login_flow.dart';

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
    // 从系统无障碍/通知授权页返回后立即刷新权限状态
    if (state == AppLifecycleState.resumed && mounted) {
      ref.read(douyinCaptureProvider.notifier).refreshPermissions();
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
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('剪贴板为空，请先在抖音物流页复制运单号'),
          behavior: SnackBarBehavior.floating,
        ),
      );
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
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('未识别到有效快递单号或取件码，请检查输入'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      HapticFeedback.mediumImpact();
      final messenger = ScaffoldMessenger.of(context);
      await Navigator.of(context).maybePop();
      messenger.showSnackBar(
        SnackBar(
          content: Text('已添加抖音包裹（${pkg.effectiveCourier.shortName}），正在同步物流'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(douyinCaptureProvider);
    final activeCount = ref.watch(activeDouyinPackageCountProvider);
    final brandColor = platformBrandColor('douyin');
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // 顶部标题栏
            Row(
              children: [
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: brandColor,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Icon(
                    Icons.music_note_rounded,
                    color: Colors.white,
                    size: 22,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '抖音商城来源',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        activeCount > 0
                            ? '当前追踪中 $activeCount 件抖音包裹 · 数据仅存本机'
                            : '免登录零互踢，入库单号后后台自动追物流',
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),

            const SizedBox(height: 18),

            // 区块 1：快速导入运单号 / 物流文本
            _SectionCard(
              title: '快速导入抖音包裹',
              subtitle: '在抖音订单物流页点「复制单号」，粘贴后自动追踪全程轨迹',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    key: const ValueKey('douyin_tracking_input'),
                    controller: _trackingCtrl,
                    onChanged: _onInputChanged,
                    minLines: 1,
                    maxLines: 3,
                    decoration: InputDecoration(
                      hintText: '输入或粘贴运单号 / 抖音物流复制文本',
                      hintStyle: const TextStyle(fontSize: 13.5),
                      filled: true,
                      fillColor: AppColors.background,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: BorderSide.none,
                      ),
                      suffixIcon: TextButton(
                        onPressed: _pasteFromClipboard,
                        child: const Text('粘贴'),
                      ),
                    ),
                  ),
                  if (_preview != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFF34C759).withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.check_circle_rounded,
                            size: 15,
                            color: Color(0xFF34C759),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              _buildPreviewText(_preview!),
                              style: const TextStyle(
                                fontSize: 12,
                                color: Color(0xFF1F7A38),
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ],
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
                            hintText: '商品名（选填）',
                            hintStyle: const TextStyle(fontSize: 13),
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
                            hintText: '手机后4位',
                            hintStyle: const TextStyle(fontSize: 13),
                            counterText: '',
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
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          key: const ValueKey('douyin_import_submit'),
                          onPressed: _submitting ? null : _submitManualImport,
                          style: FilledButton.styleFrom(
                            backgroundColor: brandColor,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: const Text(
                            '添加并追物流',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      OutlinedButton.icon(
                        onPressed: () async {
                          HapticFeedback.lightImpact();
                          final opened = await ref
                              .read(douyinCaptureProvider.notifier)
                              .openDouyinApp();
                          if (!opened && context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('未检测到抖音或抖音商城 App'),
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                          }
                        },
                        style: OutlinedButton.styleFrom(
                          foregroundColor: brandColor,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        icon: const Icon(Icons.open_in_new_rounded, size: 16),
                        label: const Text('打开抖音'),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            const SizedBox(height: 14),

            // 区块 2：端侧自动采集通道
            _SectionCard(
              title: '自动捕获通道',
              subtitle: '抖音无个人网页版订单中心，推荐开启「订单页静默抓单」实现无感入库',
              child: Column(
                children: [
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      '剪贴板单号自动识别',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                    ),
                    subtitle: const Text(
                      '免权限 · 切回 Parcly 自动识别新复制的快递单号',
                      style: TextStyle(fontSize: 12),
                    ),
                    value: state.clipboardAutoDetect,
                    onChanged: (v) => ref
                        .read(douyinCaptureProvider.notifier)
                        .setClipboardAutoDetect(v),
                  ),
                  const Divider(height: 1),
                  _PermissionRow(
                    title: '抖音订单/物流页静默抓单',
                    subtitle: state.permissions.accessibilityEnabled
                        ? '已授权无障碍 · 仅在抖音及抖音商城内生效'
                        : '打开抖音「查看物流」自动同步商品名、单号与轨迹（支持隐私号）',
                    granted: state.permissions.accessibilityEnabled,
                    switchValue: state.silentAccessibilityCapture,
                    onToggleSwitch: (v) => ref
                        .read(douyinCaptureProvider.notifier)
                        .setSilentAccessibilityCapture(v),
                    onRequestPermission: () => ref
                        .read(douyinCaptureProvider.notifier)
                        .openAccessibilitySettings(),
                  ),
                  if (state.permissions.accessibilityEnabled) ...[
                    Padding(
                      padding: const EdgeInsets.only(left: 12),
                      child: SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          '在抖音内显示右侧手动「抓」悬浮球',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                        ),
                        subtitle: Text(
                          state.permissions.overlayEnabled
                              ? '离开抖音自动隐藏，点击可强制抓取当前页'
                              : '开启需授予悬浮窗权限，离开抖音自动隐藏',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        value: state.floatingBallEnabled &&
                            state.permissions.overlayEnabled,
                        onChanged: (v) async {
                          final notifier =
                              ref.read(douyinCaptureProvider.notifier);
                          if (v && !state.permissions.overlayEnabled) {
                            await notifier.setFloatingBallEnabled(true);
                            await notifier.openOverlaySettings();
                          } else {
                            await notifier.setFloatingBallEnabled(v);
                          }
                        },
                      ),
                    ),
                  ],
                  const Divider(height: 1),
                  _PermissionRow(
                    title: '通知栏发货与取件码监听',
                    subtitle: state.permissions.notificationListenerEnabled
                        ? '已授权通知使用权 · 后台捕获抖音推送与丰巢/兔喜/菜鸟取件码'
                        : '后台自动捕获抖音发货通知及非菜鸟快递柜取件码',
                    granted: state.permissions.notificationListenerEnabled,
                    switchValue: state.notificationCaptureEnabled,
                    onToggleSwitch: (v) => ref
                        .read(douyinCaptureProvider.notifier)
                        .setNotificationCaptureEnabled(v),
                    onRequestPermission: () => ref
                        .read(douyinCaptureProvider.notifier)
                        .openNotificationListenerSettings(),
                  ),
                ],
              ),
            ),

            if (activeCount > 0) ...[
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton.tonalIcon(
                  onPressed: () {
                    HapticFeedback.lightImpact();
                    Navigator.of(context).pop();
                    syncSinglePlatform(ref, 'douyin');
                  },
                  icon: const Icon(Icons.sync_rounded, size: 18),
                  label: Text('立即刷新 $activeCount 件抖音包裹物流'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _buildPreviewText(DouyinParsedCapture parsed) {
    final parts = <String>[];
    if (parsed.courier != CourierType.other) {
      parts.add(parsed.courier.displayName);
    }
    if (parsed.hasTracking) {
      parts.add('单号 ${parsed.trackingNumber}');
    }
    if (parsed.hasPickupCode) {
      parts.add('取件码 ${parsed.pickupCode}');
    }
    return '已识别：${parts.join(' · ')}';
  }
}

class _SectionCard extends StatelessWidget {
  final String title;
  final String subtitle;
  final Widget child;

  const _SectionCard({
    required this.title,
    required this.subtitle,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: const TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
                color: AppColors.textPrimary,
              ),
            ),
            const SizedBox(height: 3),
            Text(
              subtitle,
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 10),
            child,
          ],
        ),
      ),
    );
  }
}

class _PermissionRow extends StatelessWidget {
  final String title;
  final String subtitle;
  final bool granted;
  final bool switchValue;
  final ValueChanged<bool> onToggleSwitch;
  final VoidCallback onRequestPermission;

  const _PermissionRow({
    required this.title,
    required this.subtitle,
    required this.granted,
    required this.switchValue,
    required this.onToggleSwitch,
    required this.onRequestPermission,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (granted)
            Switch.adaptive(
              value: switchValue,
              onChanged: onToggleSwitch,
            )
          else
            FilledButton.tonal(
              onPressed: onRequestPermission,
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text(
                '去开启',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
            ),
        ],
      ),
    );
  }
}
