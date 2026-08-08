import 'dart:io';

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

enum TransferMode { send, receive }

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final Set<String> _selectedSendPeerIds = {};
  TransferMode _currentMode = TransferMode.send;

  BuildContext? _activeOfferDialogContext;
  String? _activeOfferTransferId;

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
    });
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
    if (bytes < 1024 * 1024 * 1024)
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// Returns the connection state for a peer tile based on the service status.
  PeerConnectionState _peerState(TransferService svc, String deviceId) {
    return svc.peerConnectionStatus[deviceId] ?? PeerConnectionState.idle;
  }

  Future<bool> _showIncomingPairRequestDialog(PeerInfo from) async {
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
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
              style: const TextStyle(color: AppTheme.textSecondary, fontSize: 14),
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
      ),
    );
    return result ?? false;
  }

  /// Tap handler for send-mode peer tiles: initiates paired connection or asks to disconnect.
  void _onSendPeerTap(TransferService svc, PeerInfo peer) {
    if (svc.peerConnectionStatus[peer.deviceId] ==
        PeerConnectionState.connected) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: Text('Disconnect from ${peer.deviceName}?'),
          content: Text(
              'This will close the active connection with ${peer.deviceName}.'),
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
              child:
                  const Text('Disconnect', style: TextStyle(color: Colors.white)),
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
      (p) => svc.peerConnectionStatus[p.deviceId] == PeerConnectionState.connected,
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
          appBar: AppBar(
            title: const Text('SwarmDrop',
                style: TextStyle(fontWeight: FontWeight.w700)),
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
          floatingActionButton: _currentMode == TransferMode.send
              ? AnimatedOpacity(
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
                                color:
                                    AppTheme.accentDark.withValues(alpha: 0.4),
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
                          color:
                              canSend ? Colors.white : AppTheme.textSecondary,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                )
              : null,
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 100),
            children: [
              // Mode Switcher Bar
              Container(
                decoration: BoxDecoration(
                  color: AppTheme.surface,
                  borderRadius: BorderRadius.circular(12),
                ),
                padding: const EdgeInsets.all(4),
                child: Row(
                  children: [
                    Expanded(
                      child: _ModeButton(
                        label: 'Send Files',
                        icon: Icons.upload_rounded,
                        isSelected: _currentMode == TransferMode.send,
                        onTap: () =>
                            setState(() => _currentMode = TransferMode.send),
                      ),
                    ),
                    Expanded(
                      child: _ModeButton(
                        label: 'Receive Files',
                        icon: Icons.download_rounded,
                        isSelected: _currentMode == TransferMode.receive,
                        onTap: () =>
                            setState(() => _currentMode = TransferMode.receive),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              if (_currentMode == TransferMode.receive) ...[
                // Receive Mode Settings Card
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: AppTheme.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: svc.receiveModeEnabled
                          ? AppTheme.accent.withValues(alpha: 0.3)
                          : Colors.transparent,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        svc.receiveModeEnabled
                            ? Icons.radar_rounded
                            : Icons.radar_outlined,
                        color: svc.receiveModeEnabled
                            ? AppTheme.accent
                            : AppTheme.textSecondary,
                        size: 32,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              svc.receiveModeEnabled
                                  ? 'Ready to Receive Files'
                                  : 'Receiving Disabled',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 15,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              svc.receiveModeEnabled
                                  ? 'Visible to nearby devices as "${svc.deviceName}". Requires confirmation.'
                                  : 'Turn on to accept files from devices on this network.',
                              style: const TextStyle(
                                color: AppTheme.textSecondary,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        value: svc.receiveModeEnabled,
                        activeThumbColor: AppTheme.accent,
                        onChanged: (val) => svc.setReceiveMode(val),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                _SectionHeader(
                  title: 'Devices to receive from',
                  trailing: Text(
                    svc.allowedReceivePeerIds.isEmpty
                        ? 'All network devices'
                        : '${svc.allowedReceivePeerIds.length} selected',
                    style: const TextStyle(
                        color: AppTheme.textSecondary, fontSize: 12),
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
                        selected:
                            svc.allowedReceivePeerIds.contains(p.deviceId),
                        connectionState: _peerState(svc, p.deviceId),
                        onTap: () {
                          if (_peerState(svc, p.deviceId) ==
                              PeerConnectionState.connected) {
                            _onSendPeerTap(svc, p);
                          } else {
                            svc.toggleAllowedReceivePeer(p.deviceId);
                          }
                        },
                      ),
                    ),
                  ),
              ] else ...[
                // Send Mode Devices List
                _SectionHeader(
                  title: 'Nearby devices',
                  trailing: svc.peers.isEmpty
                      ? null
                      : Text('${svc.peers.length} found',
                          style: const TextStyle(
                              color: AppTheme.textSecondary, fontSize: 12)),
                ),
                const SizedBox(height: 4),
                // Hint text about tapping to connect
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
              ],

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
                        ...active.map((s) => TransferProgressCard(session: s)),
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
        );
      },
    );
  }
}

class _ModeButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool isSelected;
  final VoidCallback onTap;

  const _ModeButton({
    required this.label,
    required this.icon,
    required this.isSelected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isSendMode = label.toLowerCase().contains('send');
    final gradient =
        isSendMode ? AppTheme.primaryGradient : AppTheme.receiveGradient;
    final shadowColor = isSendMode ? AppTheme.accentDark : AppTheme.accent;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            gradient: isSelected ? gradient : null,
            color: isSelected ? null : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            boxShadow: isSelected
                ? [
                    BoxShadow(
                      color: shadowColor.withValues(alpha: 0.35),
                      blurRadius: 10,
                      offset: const Offset(0, 3),
                    ),
                  ]
                : null,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 19,
                color: isSelected ? Colors.white : AppTheme.textSecondary,
              ),
              const SizedBox(width: 8),
              Text(
                label,
                style: TextStyle(
                  fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                  color: isSelected ? Colors.white : AppTheme.textSecondary,
                  fontSize: 14,
                ),
              ),
            ],
          ),
        ),
      ),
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
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(14),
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
    );
  }
}
