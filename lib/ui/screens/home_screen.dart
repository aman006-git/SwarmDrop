import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/models/file_manifest.dart';
import '../../core/models/peer_info.dart';
import '../../core/models/transfer_session.dart';
import '../../services/transfer_service.dart';
import '../theme/app_theme.dart';
import '../widgets/cobalt_waves_background.dart';
import '../widgets/peer_tile.dart';
import '../widgets/transfer_progress_card.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  BuildContext? _activeOfferDialogContext;
  String? _activeOfferTransferId;

  BuildContext? _activePairDialogContext;
  String? _activePairRequesterId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final svc = Provider.of<TransferService>(context, listen: false);
      svc.onIncomingOfferPrompt = _showIncomingOfferDialog;
      svc.onOfferCancelledPrompt = _handleOfferCancelled;
      svc.onIncomingPairRequestPrompt = _showIncomingPairRequestDialog;
      svc.onPairRequestCancelledPrompt = _handlePairRequestCancelled;
    });
  }

  void _handlePairRequestCancelled(String requesterId) {
    if (_activePairRequesterId == requesterId &&
        _activePairDialogContext != null) {
      if (Navigator.canPop(_activePairDialogContext!)) {
        Navigator.pop(_activePairDialogContext!, false);
      }
      _activePairRequesterId = null;
      _activePairDialogContext = null;
    }
  }

  void _handleOfferCancelled(String transferId) {
    if (_activeOfferTransferId == transferId &&
        _activeOfferDialogContext != null) {
      if (Navigator.canPop(_activeOfferDialogContext!)) {
        Navigator.pop(_activeOfferDialogContext!, false);
      }
      _activeOfferTransferId = null;
      _activeOfferDialogContext = null;
    }
  }

  Future<bool> _showIncomingOfferDialog(
      FileManifest manifest, PeerInfo from) async {
    _activeOfferTransferId = manifest.transferId;
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        _activeOfferDialogContext = ctx;
        return AlertDialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: AppTheme.accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Icon(Icons.download_rounded,
                    color: AppTheme.accent, size: 20),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Text(
                  'Incoming File Offer',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.2,
                    color: AppTheme.cardTextPrimary,
                  ),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${from.deviceName} (${from.ip}) wants to send you a file:',
                style: const TextStyle(
                  color: AppTheme.textSecondary,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppTheme.surfaceAlt,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppTheme.border, width: 1.0),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.insert_drive_file_outlined,
                        color: AppTheme.accentLight, size: 24),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            manifest.fileName,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 13.5,
                              color: AppTheme.cardTextPrimary,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _formatBytes(manifest.fileSize),
                            style: const TextStyle(
                              color: AppTheme.textMuted,
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Decline',
                  style: TextStyle(color: AppTheme.danger)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.accent,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text(
                'Accept',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        );
      },
    );
    _activeOfferTransferId = null;
    _activeOfferDialogContext = null;
    return result ?? false;
  }

  Future<void> _pickAndSend(TransferService svc) async {
    final targets = svc.peers
        .where((p) =>
            svc.peerConnectionStatus[p.deviceId] ==
            PeerConnectionState.connected)
        .toList();

    if (targets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'No connected devices available. Tap a device to connect first.'),
        ),
      );
      return;
    }

    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      withReadStream: false,
    );
    if (result == null || result.files.isEmpty) return;

    final selectedFiles = result.files
        .where((f) => f.path != null)
        .map((f) => File(f.path!))
        .toList();
    if (selectedFiles.isEmpty) return;

    if (!mounted) return;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          content: const Row(
            children: [
              SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              SizedBox(width: 16),
              Expanded(
                child: Text(
                  'Preparing transfer…',
                  style: TextStyle(
                    fontWeight: FontWeight.w500,
                    fontSize: 14,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    try {
      await svc.sendFiles(selectedFiles, targets);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to send files: $e')),
        );
      }
    } finally {
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// Returns the connection state for a peer tile based on the service status.
  PeerConnectionState _peerState(TransferService svc, String deviceId) {
    return svc.peerConnectionStatus[deviceId] ?? PeerConnectionState.idle;
  }

  Future<bool> _showIncomingPairRequestDialog(PeerInfo from) async {
    _activePairRequesterId = from.deviceId;
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        _activePairDialogContext = ctx;
        return AlertDialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: AppTheme.accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Icon(Icons.sensors_rounded,
                    color: AppTheme.accent, size: 20),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Text(
                  'Connection Request',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.2,
                    color: AppTheme.cardTextPrimary,
                  ),
                ),
              ),
            ],
          ),
          content: Text(
            '${from.deviceName} (${from.ip}) wants to connect for transfers.',
            style: const TextStyle(
              color: AppTheme.textSecondary,
              fontSize: 13,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Decline',
                  style: TextStyle(color: AppTheme.danger)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.accent,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text(
                'Connect',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        );
      },
    );
    _activePairRequesterId = null;
    _activePairDialogContext = null;
    return result ?? false;
  }

  /// Tap handler for send-mode peer tiles: initiates paired connection, asks to cancel pending request, or asks to disconnect.
  void _onSendPeerTap(TransferService svc, PeerInfo peer) {
    final state =
        svc.peerConnectionStatus[peer.deviceId] ?? PeerConnectionState.idle;

    if (state == PeerConnectionState.connected) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: const Text(
            'Disconnect device?',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: AppTheme.cardTextPrimary,
            ),
          ),
          content: Text(
            'Do you want to disconnect from ${peer.deviceName}?',
            style: const TextStyle(
              color: AppTheme.textSecondary,
              fontSize: 13,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.danger,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () {
                Navigator.pop(ctx);
                svc.disconnectPeer(peer.deviceId);
              },
              child: const Text('Disconnect'),
            ),
          ],
        ),
      );
    } else if (state == PeerConnectionState.connecting) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: const Text(
            'Cancel connection request?',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: AppTheme.cardTextPrimary,
            ),
          ),
          content: Text(
            'Cancel pending connection to ${peer.deviceName}?',
            style: const TextStyle(
              color: AppTheme.textSecondary,
              fontSize: 13,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Keep Waiting'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.danger,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () {
                Navigator.pop(ctx);
                svc.cancelPairing(peer.deviceId);
              },
              child: const Text('Cancel Request'),
            ),
          ],
        ),
      );
    } else {
      svc.requestPairing(peer);
    }
  }

  /// True when at least one connected peer is available.
  bool _canSend(TransferService svc) {
    return svc.peers.any(
      (p) =>
          svc.peerConnectionStatus[p.deviceId] == PeerConnectionState.connected,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<TransferService>(
      builder: (context, svc, _) {
        if (!svc.isReady) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }

        final canSend = _canSend(svc);

        return Scaffold(
          backgroundColor: AppTheme.bg,
          extendBodyBehindAppBar: true,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            title: const Text(
              'SwarmDrop',
              style: TextStyle(
                color: AppTheme.textPrimary,
                fontWeight: FontWeight.w700,
                fontSize: 20,
                letterSpacing: -0.4,
              ),
            ),
            actions: [
              Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Center(
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: AppTheme.surfaceAlt,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: AppTheme.border,
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: const BoxDecoration(
                            color: AppTheme.success,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          svc.deviceName,
                          style: const TextStyle(
                            color: AppTheme.textPrimary,
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          floatingActionButton: AnimatedOpacity(
            opacity: canSend ? 1.0 : 0.5,
            duration: const Duration(milliseconds: 180),
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                boxShadow: canSend
                    ? [
                        BoxShadow(
                          color: AppTheme.accent.withValues(alpha: 0.25),
                          blurRadius: 10,
                          offset: const Offset(0, 3),
                        ),
                      ]
                    : null,
              ),
              child: FloatingActionButton.extended(
                onPressed: canSend ? () => _pickAndSend(svc) : null,
                backgroundColor:
                    canSend ? AppTheme.accent : AppTheme.surfaceAlt,
                elevation: 0,
                highlightElevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(
                    color: canSend
                        ? AppTheme.accentLight.withValues(alpha: 0.3)
                        : AppTheme.border,
                    width: 1.0,
                  ),
                ),
                icon: Icon(
                  Icons.arrow_upward_rounded,
                  color: canSend ? Colors.white : AppTheme.textMuted,
                  size: 18,
                ),
                label: Text(
                  canSend ? 'Send files' : 'Select device to send',
                  style: TextStyle(
                    color: canSend ? Colors.white : AppTheme.textMuted,
                    fontWeight: FontWeight.w600,
                    fontSize: 13.5,
                  ),
                ),
              ),
            ),
          ),
          body: Stack(
            children: [
              // Clean ambient backdrop
              const Positioned.fill(
                child: CobaltWavesBackground(),
              ),
              // Main content list
              Positioned.fill(
                child: ListView(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    MediaQuery.of(context).padding.top + kToolbarHeight + 8,
                    16,
                    100,
                  ),
                  children: [
                    // Nearby devices section
                    _SectionHeader(
                      title: 'NEARBY DEVICES',
                      trailing: svc.peers.isEmpty
                          ? null
                          : Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: AppTheme.surfaceAlt,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                    color: AppTheme.border, width: 1.0),
                              ),
                              child: Text(
                                '${svc.peers.length}',
                                style: const TextStyle(
                                  color: AppTheme.textSecondary,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                    ),
                    const SizedBox(height: 8),
                    if (svc.peers.isEmpty)
                      const _EmptyPeersHint()
                    else
                      ...svc.peers.map(
                        (p) => Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: PeerTile(
                            peer: p,
                            selected: false,
                            connectionState: _peerState(svc, p.deviceId),
                            onTap: () => _onSendPeerTap(svc, p),
                          ),
                        ),
                      ),

                    // ── Transfer sections (Sending & Receiving) ────────────────────
                    ValueListenableBuilder<List<TransferSession>>(
                      valueListenable: svc.sessionNotifier,
                      builder: (context, allSessions, _) {
                        final sending = allSessions
                            .where((s) =>
                                s.direction == TransferDirection.sending &&
                                s.status != TransferStatus.completed &&
                                s.status != TransferStatus.cancelled)
                            .toList();
                        final receiving = allSessions
                            .where((s) =>
                                s.direction == TransferDirection.receiving &&
                                s.status != TransferStatus.completed &&
                                s.status != TransferStatus.cancelled)
                            .toList();
                        final finished = allSessions
                            .where((s) => s.status == TransferStatus.completed)
                            .toList();

                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // ── Sending (Outgoing) Section ──
                            if (sending.isNotEmpty) ...[
                              const SizedBox(height: 24),
                              _SectionHeader(
                                title: 'SENDING',
                                icon: Icons.arrow_upward_rounded,
                                iconColor: AppTheme.accent,
                                trailing: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(
                                    color:
                                        AppTheme.accent.withValues(alpha: 0.15),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    '${sending.length}',
                                    style: const TextStyle(
                                      color: AppTheme.accentLight,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 8),
                              ...sending.map((s) => TransferProgressCard(
                                    key: ValueKey(s.manifest.transferId),
                                    session: s,
                                  )),
                            ],

                            // ── Receiving (Incoming) Section ──
                            if (receiving.isNotEmpty) ...[
                              const SizedBox(height: 24),
                              _SectionHeader(
                                title: 'RECEIVING',
                                icon: Icons.arrow_downward_rounded,
                                iconColor: AppTheme.accentLight,
                                trailing: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: AppTheme.accentLight
                                        .withValues(alpha: 0.15),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    '${receiving.length}',
                                    style: const TextStyle(
                                      color: AppTheme.accentLight,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 8),
                              ...receiving.map((s) => TransferProgressCard(
                                    key: ValueKey(s.manifest.transferId),
                                    session: s,
                                  )),
                            ],

                            // ── Completed Transfers ──
                            if (finished.isNotEmpty) ...[
                              const SizedBox(height: 24),
                              _SectionHeader(
                                title: 'COMPLETED',
                                icon: Icons.check_circle_outline_rounded,
                                iconColor: AppTheme.success,
                                trailing: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: AppTheme.surfaceAlt,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                        color: AppTheme.border, width: 1.0),
                                  ),
                                  child: Text(
                                    '${finished.length}',
                                    style: const TextStyle(
                                      color: AppTheme.textSecondary,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 8),
                              ...finished.map((s) => TransferProgressCard(
                                    key: ValueKey(s.manifest.transferId),
                                    session: s,
                                  )),
                            ],
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;
  final Widget? trailing;
  final IconData? icon;
  final Color? iconColor;

  const _SectionHeader({
    required this.title,
    this.trailing,
    this.icon,
    this.iconColor,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: iconColor ?? AppTheme.textMuted),
              const SizedBox(width: 6),
            ],
            Text(
              title,
              style: const TextStyle(
                fontWeight: FontWeight.w600,
                fontSize: 11.5,
                letterSpacing: 0.8,
                color: AppTheme.textMuted,
              ),
            ),
          ],
        ),
        if (trailing != null) trailing!,
      ],
    );
  }
}

class _EmptyPeersHint extends StatefulWidget {
  const _EmptyPeersHint();

  @override
  State<_EmptyPeersHint> createState() => _EmptyPeersHintState();
}

class _EmptyPeersHintState extends State<_EmptyPeersHint>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1800),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: AppTheme.border,
          width: 1,
        ),
      ),
      child: Row(
        children: [
          _AnimatedRadarIcon(controller: _controller),
          const SizedBox(width: 14),
          const Expanded(
            child: Text(
              'Searching for other SwarmDrop devices on this Wi-Fi network…',
              style: TextStyle(
                color: AppTheme.textSecondary,
                fontSize: 12.5,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AnimatedRadarIcon extends StatelessWidget {
  final AnimationController controller;

  const _AnimatedRadarIcon({required this.controller});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 32,
      height: 32,
      child: AnimatedBuilder(
        animation: controller,
        builder: (context, child) {
          final t = controller.value;
          return Stack(
            alignment: Alignment.center,
            children: [
              // Outer radar ripple wave
              Transform.scale(
                scale: 0.7 + (t * 0.5),
                child: Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: AppTheme.accent
                          .withValues(alpha: (1.0 - t).clamp(0.0, 1.0) * 0.4),
                      width: 1.5,
                    ),
                  ),
                ),
              ),
              // Center badge with icon
              Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: AppTheme.accent.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.wifi_tethering_rounded,
                  color: AppTheme.accent,
                  size: 15,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
