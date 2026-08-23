import 'dart:io';
import 'dart:ui';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/models/file_manifest.dart';
import '../../core/models/peer_info.dart';
import '../../core/models/transfer_session.dart';
import '../../services/transfer_service.dart';
import '../theme/app_theme.dart';
import '../widgets/peer_tile.dart';
import '../widgets/transfer_progress_card.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final Set<String> _selectedSendPeerIds = {};

  BuildContext? _activeOfferDialogContext;
  String? _activeOfferTransferId;

  BuildContext? _activePairDialogContext;
  String? _activePairRequesterId;

  /// PeerInfo objects for the currently selected send targets.
  final Map<String, PeerInfo> _selectedPeersMap = {};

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
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.move_to_inbox_rounded, color: AppTheme.accent),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Incoming File Offer',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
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
                    color: AppTheme.textSecondary, fontSize: 13),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppTheme.surface,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.insert_drive_file_outlined,
                        color: AppTheme.accent, size: 28),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            manifest.fileName,
                            style: const TextStyle(
                                fontWeight: FontWeight.w600, fontSize: 14),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _formatBytes(manifest.fileSize),
                            style: const TextStyle(
                                color: AppTheme.textSecondary, fontSize: 12),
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
                  style: TextStyle(color: Colors.redAccent)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.accentDark,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Accept & Receive',
                  style: TextStyle(
                      color: Colors.white, fontWeight: FontWeight.bold)),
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
    if (_selectedSendPeerIds.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Select at least one device first')),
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
      builder: (ctx) => const PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              CircularProgressIndicator(),
              SizedBox(width: 20),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Preparing for Transfer',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );

    try {
      final targets = svc.peers
          .where((p) =>
              svc.peerConnectionStatus[p.deviceId] ==
              PeerConnectionState.connected)
          .toList();
      if (targets.isEmpty) {
        throw Exception('No connected peer available');
      }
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
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.shield_outlined, color: AppTheme.accent, size: 28),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Incoming Connection Request',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${from.deviceName} (${from.ip}) wants to connect to your SwarmDrop.',
                style:
                    const TextStyle(color: AppTheme.textSecondary, fontSize: 14),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Decline',
                  style: TextStyle(color: Colors.redAccent)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppTheme.accentDark,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text(
                'Accept & Connect',
                style:
                    TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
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
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Disconnect from device?'),
          content: Text(
              'Do you want to disconnect the active session with ${peer.deviceName}?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style:
                  ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
              onPressed: () {
                Navigator.pop(ctx);
                setState(() {
                  _selectedSendPeerIds.remove(peer.deviceId);
                  _selectedPeersMap.remove(peer.deviceId);
                });
                svc.disconnectPeer(peer.deviceId);
              },
              child: const Text('Disconnect',
                  style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      );
    } else if (state == PeerConnectionState.connecting) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Cancel connection request?'),
          content: Text(
              'Cancel the pending connection request to ${peer.deviceName}?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Keep Waiting'),
            ),
            ElevatedButton(
              style:
                  ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
              onPressed: () {
                Navigator.pop(ctx);
                svc.cancelPairing(peer.deviceId);
              },
              child: const Text('Cancel Request',
                  style: TextStyle(color: Colors.white)),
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
              body: Center(child: CircularProgressIndicator()));
        }

        final canSend = _canSend(svc);

        return Scaffold(
          extendBodyBehindAppBar: true,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            title: const Text(
              'SwarmDrop',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w900,
                fontSize: 25,
                letterSpacing: 0.8,
                shadows: [
                  Shadow(
                    color: Color(0x99A855F7),
                    blurRadius: 12,
                    offset: Offset(0, 2),
                  ),
                ],
              ),
            ),
            actions: [
              Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Center(
                  child: Text(
                    svc.deviceName,
                    style: const TextStyle(
                        color: AppTheme.textSecondary, fontSize: 13),
                  ),
                ),
              ),
            ],
          ),
          floatingActionButton: AnimatedOpacity(
            opacity: canSend ? 1.0 : 0.4,
            duration: const Duration(milliseconds: 200),
            child: Container(
              decoration: BoxDecoration(
                gradient: canSend ? AppTheme.primaryGradient : null,
                color: canSend ? null : AppTheme.surfaceAlt,
                borderRadius: BorderRadius.circular(16),
                boxShadow: canSend
                    ? [
                        BoxShadow(
                          color: AppTheme.accentDark.withValues(alpha: 0.4),
                          blurRadius: 12,
                          offset: const Offset(0, 4),
                        ),
                      ]
                    : null,
              ),
              child: FloatingActionButton.extended(
                onPressed: canSend ? () => _pickAndSend(svc) : null,
                backgroundColor: Colors.transparent,
                elevation: 0,
                highlightElevation: 0,
                icon: Icon(
                  Icons.send_rounded,
                  color: canSend ? Colors.white : AppTheme.textSecondary,
                ),
                label: Text(
                  canSend ? 'Send file' : 'Select a device',
                  style: TextStyle(
                    color: canSend ? Colors.white : AppTheme.textSecondary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
          ),
          body: Stack(
            children: [
              // Ambient Glass Background Glowing Blobs
              Positioned(
                top: -30,
                left: -40,
                child: Container(
                  width: 280,
                  height: 280,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: AppTheme.accent.withValues(alpha: 0.25),
                  ),
                ),
              ),
              Positioned(
                top: 240,
                right: -50,
                child: Container(
                  width: 300,
                  height: 300,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFF6366F1).withValues(alpha: 0.22),
                  ),
                ),
              ),
              Positioned(
                bottom: 80,
                left: -40,
                child: Container(
                  width: 250,
                  height: 250,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: AppTheme.accentLight.withValues(alpha: 0.18),
                  ),
                ),
              ),
              // Glassmorphic background blur
              Positioned.fill(
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 60, sigmaY: 60),
                  child: const SizedBox.expand(),
                ),
              ),
              // Foreground Content
              ListView(
                padding: EdgeInsets.fromLTRB(
                    16,
                    MediaQuery.of(context).padding.top + kToolbarHeight + 8,
                    16,
                    100),
                children: [
                  // Nearby devices section
                  _SectionHeader(
                    title: 'Nearby devices',
                    trailing: svc.peers.isEmpty
                        ? null
                        : Text('${svc.peers.length} found',
                            style: const TextStyle(
                                color: AppTheme.textSecondary, fontSize: 12)),
                  ),
                  const SizedBox(height: 4),
                  if (svc.peers.isNotEmpty)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 8),
                      child: Text(
                        'Tap a device to connect, then use the Send button',
                        style: TextStyle(
                            color: AppTheme.textSecondary, fontSize: 12),
                      ),
                    ),
                  const SizedBox(height: 4),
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

                  // ── Session sections ─────────────────────────────────────────
                  ValueListenableBuilder<List<TransferSession>>(
                    valueListenable: svc.sessionNotifier,
                    builder: (context, allSessions, _) {
                      final active = allSessions
                          .where((s) =>
                              s.status == TransferStatus.transferring ||
                              s.status == TransferStatus.negotiating)
                          .toList();
                      final interrupted = allSessions
                          .where((s) => s.status == TransferStatus.paused)
                          .toList();
                      final finished = allSessions
                          .where((s) => s.status == TransferStatus.completed)
                          .toList();

                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (active.isNotEmpty) ...[
                            const SizedBox(height: 24),
                            const _SectionHeader(title: 'Active transfers'),
                            const SizedBox(height: 8),
                            ...active
                                .map((s) => TransferProgressCard(session: s)),
                          ],
                          if (interrupted.isNotEmpty) ...[
                            const SizedBox(height: 24),
                            _SectionHeader(
                              title: 'Interrupted transfers',
                              trailing: Text(
                                '${interrupted.length}',
                                style: TextStyle(
                                  color: Colors.amber.shade600,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(height: 4),
                            const Text(
                              'Will resume automatically when devices reconnect',
                              style: TextStyle(
                                  color: AppTheme.textSecondary, fontSize: 12),
                            ),
                            const SizedBox(height: 8),
                            ...interrupted
                                .map((s) => TransferProgressCard(session: s)),
                          ],
                          if (finished.isNotEmpty) ...[
                            const SizedBox(height: 24),
                            const _SectionHeader(title: 'Completed'),
                            const SizedBox(height: 8),
                            ...finished
                                .map((s) => TransferProgressCard(session: s)),
                          ],
                        ],
                      );
                    },
                  ),
                ],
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
  const _SectionHeader({required this.title, this.trailing});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(title,
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
        if (trailing != null) trailing!,
      ],
    );
  }
}

class _EmptyPeersHint extends StatelessWidget {
  const _EmptyPeersHint();

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Colors.white.withValues(alpha: 0.12),
                Colors.white.withValues(alpha: 0.04),
              ],
            ),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.22),
              width: 1.2,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.18),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: const Row(
            children: [
              Icon(Icons.wifi_tethering_rounded, color: AppTheme.textSecondary),
              SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Searching for other SwarmDrop devices on this Wi-Fi network…',
                  style: TextStyle(color: AppTheme.textSecondary),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
