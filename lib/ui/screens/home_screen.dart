import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/models/file_manifest.dart';
import '../../core/models/peer_info.dart';
import '../../core/models/text_snippet.dart';
import '../../core/models/transfer_session.dart';
import '../../core/network/tls_identity.dart';
import '../../services/transfer_service.dart';
import '../../services/update_service.dart';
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
  Route<dynamic>? _activeOfferDialogRoute;
  String? _activeOfferTransferId;
  Future<void> _offerDialogQueue = Future.value();
  final Set<String> _cancelledOfferIds = {};

  Route<dynamic>? _activePairDialogRoute;
  String? _activePairRequesterId;
  Future<void> _pairDialogQueue = Future.value();
  final Set<String> _cancelledPairIds = {};

  bool _draggingWindow = false;
  bool _groupSelectMode = false;
  String? _hoveredDropPeerId;
  final Set<String> _expandedBatches = {};
  final Map<String, GlobalKey> _peerTileKeys = {};

  bool get _isDesktop =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final svc = Provider.of<TransferService>(context, listen: false);
      svc.onIncomingOfferPrompt = _showIncomingOfferDialog;
      svc.onOfferCancelledPrompt = _handleOfferCancelled;
      svc.onIncomingPairRequestPrompt = _showIncomingPairRequestDialog;
      svc.onPairRequestCancelledPrompt = _handlePairRequestCancelled;
      svc.onSecurityWarning = _showSecurityWarningDialog;
      final upd = Provider.of<UpdateService?>(context, listen: false);
      if (upd != null && !Platform.environment.containsKey('FLUTTER_TEST')) {
        Future.delayed(const Duration(seconds: 3), () {
          if (mounted) upd.checkForUpdates(silent: true);
        });
      }
    });
  }

  void _showSecurityWarningDialog(
      String peerName, String expectedFp, String actualFp) {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: const Row(
          children: [
            Icon(Icons.gpp_bad_rounded, color: AppTheme.danger, size: 22),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Certificate Changed',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.cardTextPrimary,
                ),
              ),
            ),
          ],
        ),
        content: Text(
          '$peerName presented a different TLS certificate than previously pinned.\n\n'
          'Expected: ${TlsIdentity.formatShortFingerprint(expectedFp)}\n'
          'Received: ${TlsIdentity.formatShortFingerprint(actualFp)}\n\n'
          'Connection was blocked to protect against tampering. If you reinstalled the app on $peerName, disconnect and pair again.',
          style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13),
        ),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  void _removeDialogRoute(Route<dynamic>? route) {
    if (route == null || !mounted) return;
    if (route.isActive) {
      Navigator.of(context, rootNavigator: true).removeRoute(route);
    }
  }

  void _handlePairRequestCancelled(String requesterId) {
    if (_activePairRequesterId == requesterId) {
      _removeDialogRoute(_activePairDialogRoute);
      _activePairRequesterId = null;
      _activePairDialogRoute = null;
    } else {
      _cancelledPairIds.add(requesterId);
    }
  }

  void _handleOfferCancelled(String transferId) {
    if (_activeOfferTransferId == transferId) {
      _removeDialogRoute(_activeOfferDialogRoute);
      _activeOfferTransferId = null;
      _activeOfferDialogRoute = null;
    } else {
      _cancelledOfferIds.add(transferId);
    }
  }

  Future<IncomingOfferDecision?> _showIncomingOfferDialog(
      FileManifest manifest, PeerInfo from) {
    final completer = Completer<IncomingOfferDecision?>();
    _offerDialogQueue = _offerDialogQueue.then((_) async {
      final res = await _presentIncomingOfferDialog(manifest, from);
      if (!completer.isCompleted) completer.complete(res);
    }).catchError((_) {
      if (!completer.isCompleted) {
        completer.complete(const IncomingOfferDecision(accepted: false));
      }
    });
    return completer.future;
  }

  Future<IncomingOfferDecision?> _presentIncomingOfferDialog(
      FileManifest manifest, PeerInfo from) async {
    if (_cancelledOfferIds.remove(manifest.transferId) || !mounted) {
      return const IncomingOfferDecision(accepted: false);
    }
    _activeOfferTransferId = manifest.transferId;
    final isBatch = manifest.batchId != null && (manifest.batchCount ?? 1) > 1;
    final displayBytes = isBatch
        ? (manifest.batchTotalBytes ?? manifest.fileSize)
        : manifest.fileSize;
    final displayTitle = isBatch
        ? '${manifest.batchCount} files'
        : manifest.fileName;
    final displaySub = isBatch
        ? '${_formatBytes(displayBytes)} total · includes ${manifest.relativePath.isNotEmpty ? manifest.relativePath : manifest.fileName}'
        : _formatBytes(displayBytes);
    bool alwaysAccept = false;

    final result = await showDialog<IncomingOfferDecision>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        _activeOfferDialogRoute = ModalRoute.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14)),
            title: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: AppTheme.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    isBatch
                        ? Icons.folder_zip_outlined
                        : Icons.download_rounded,
                    color: AppTheme.accent,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    isBatch ? 'Incoming Batch Offer' : 'Incoming File Offer',
                    style: const TextStyle(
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
                  isBatch
                      ? '${from.deviceName} wants to send you ${manifest.batchCount} files:'
                      : '${from.deviceName} wants to send you a file:',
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
                      Icon(
                        isBatch
                            ? Icons.inventory_2_outlined
                            : Icons.insert_drive_file_outlined,
                        color: AppTheme.accentLight,
                        size: 24,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              displayTitle,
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
                              displaySub,
                              style: const TextStyle(
                                color: AppTheme.textMuted,
                                fontSize: 11.5,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () =>
                      setDialogState(() => alwaysAccept = !alwaysAccept),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 22,
                          height: 22,
                          child: Checkbox(
                            value: alwaysAccept,
                            activeColor: AppTheme.accent,
                            onChanged: (v) => setDialogState(
                                () => alwaysAccept = v ?? false),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Always accept from ${from.deviceName}',
                            style: const TextStyle(
                              color: AppTheme.textSecondary,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(
                  ctx,
                  const IncomingOfferDecision(accepted: false),
                ),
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
                onPressed: () => Navigator.pop(
                  ctx,
                  IncomingOfferDecision(
                    accepted: true,
                    alwaysAcceptPeer: alwaysAccept,
                  ),
                ),
                child: Text(
                  isBatch ? 'Accept All' : 'Accept',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        );
      },
    );
    if (_activeOfferTransferId == manifest.transferId) {
      _activeOfferTransferId = null;
      _activeOfferDialogRoute = null;
    }
    return result ?? const IncomingOfferDecision(accepted: false);
  }

  List<PeerInfo> _connectedTargets(TransferService svc) => svc.activeSendTargets;

  Future<void> _pickAndSend(TransferService svc,
      {List<PeerInfo>? overrideTargets}) async {
    final targets = overrideTargets ?? _connectedTargets(svc);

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

    try {
      await svc.sendFiles(selectedFiles, targets);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to send files: $e')),
        );
      }
    }
  }

  Future<void> _pickFolderAndSend(TransferService svc,
      {List<PeerInfo>? overrideTargets}) async {
    final targets = overrideTargets ?? _connectedTargets(svc);
    if (targets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'No connected devices available. Tap a device to connect first.'),
        ),
      );
      return;
    }

    final dirPath = await FilePicker.platform.getDirectoryPath();
    if (dirPath == null || dirPath.isEmpty || !mounted) return;

    await _sendDroppedPaths(svc, [dirPath], targets);
  }

  Future<void> _sendDroppedPaths(
    TransferService svc,
    List<String> paths,
    List<PeerInfo> targets,
  ) async {
    if (targets.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
                'Connect to a device first, then drop files or folders to send.'),
          ),
        );
      }
      return;
    }
    try {
      final count = await svc.sendPaths(paths, targets);
      if (!mounted) return;
      if (count == 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No files found in selection')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to send: $e')),
        );
      }
    }
  }

  Future<void> _showSendTextDialog(
      TransferService svc, List<PeerInfo> targets) async {
    if (targets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'No connected devices available. Tap a device to connect first.'),
        ),
      );
      return;
    }

    final targetLabel = targets.length == 1
        ? targets.first.deviceName
        : '${targets.length} connected devices';

    final textToSend = await showDialog<String>(
      context: context,
      builder: (ctx) => SendTextDialog(targetLabel: targetLabel),
    );

    if (textToSend == null || textToSend.isEmpty || !mounted) return;
    try {
      final ok = await svc.sendTextSnippet(textToSend, targets);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              ok
                  ? 'Text sent to $targetLabel'
                  : 'Failed to deliver text to $targetLabel',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to send text: $e')),
        );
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

  Future<bool> _showIncomingPairRequestDialog(PeerInfo from) {
    final completer = Completer<bool>();
    _pairDialogQueue = _pairDialogQueue.then((_) async {
      final res = await _presentIncomingPairRequestDialog(from);
      if (!completer.isCompleted) completer.complete(res);
    }).catchError((_) {
      if (!completer.isCompleted) completer.complete(false);
    });
    return completer.future;
  }

  Future<bool> _presentIncomingPairRequestDialog(PeerInfo from) async {
    if (_cancelledPairIds.remove(from.deviceId) || !mounted) {
      return false;
    }
    _activePairRequesterId = from.deviceId;
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        _activePairDialogRoute = ModalRoute.of(ctx);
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
            '${from.deviceName} wants to connect for transfers.',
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
    if (_activePairRequesterId == from.deviceId) {
      _activePairRequesterId = null;
      _activePairDialogRoute = null;
    }
    return result ?? false;
  }

  /// Tap handler for send-mode peer tiles: initiates paired connection, asks to cancel pending request, or asks to disconnect.
  void _onSendPeerTap(TransferService svc, PeerInfo peer) {
    final state =
        svc.peerConnectionStatus[peer.deviceId] ?? PeerConnectionState.idle;

    if (state == PeerConnectionState.connected) {
      showModalBottomSheet<void>(
        context: context,
        backgroundColor: AppTheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setSheetState) {
            final isTrusted = svc.isPeerAutoAccepted(peer.deviceId);
            return SafeArea(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: AppTheme.border,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: AppTheme.success.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Icon(
                              peer.platform == DevicePlatform.windows
                                  ? Icons.desktop_windows_rounded
                                  : peer.platform == DevicePlatform.android
                                      ? Icons.phone_android_rounded
                                      : Icons.devices_other_rounded,
                              color: AppTheme.success,
                              size: 20,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  peer.deviceName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 15.5,
                                    color: AppTheme.textPrimary,
                                  ),
                                ),
                                Text(
                                  '${peer.platform == DevicePlatform.windows ? 'Windows' : (peer.platform == DevicePlatform.android ? 'Android' : 'Device')} · Paired',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: AppTheme.textMuted,
                                  ),
                                ),
                                if ((svc.peerFingerprintFor(peer.deviceId) ?? '')
                                    .isNotEmpty)
                                  Row(
                                    children: [
                                      const Icon(
                                        Icons.lock_outline_rounded,
                                        size: 11,
                                        color: AppTheme.success,
                                      ),
                                      const SizedBox(width: 4),
                                      Expanded(
                                        child: Text(
                                          'TLS · ${TlsIdentity.formatShortFingerprint(svc.peerFingerprintFor(peer.deviceId)!)}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 11,
                                            color: AppTheme.success,
                                            fontWeight: FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.upload_file_rounded,
                            color: AppTheme.accentLight),
                        title: const Text('Send Files'),
                        subtitle: const Text('Pick one or more files'),
                        onTap: () {
                          Navigator.pop(ctx);
                          _pickAndSend(svc, overrideTargets: [peer]);
                        },
                      ),
                      ListTile(
                        leading: const Icon(Icons.drive_folder_upload_rounded,
                            color: AppTheme.accentLight),
                        title: const Text('Send Folder'),
                        subtitle: const Text(
                            'Preserve subfolders in a single batch'),
                        onTap: () {
                          Navigator.pop(ctx);
                          _pickFolderAndSend(svc, overrideTargets: [peer]);
                        },
                      ),
                      ListTile(
                        leading: const Icon(Icons.content_paste_go_rounded,
                            color: AppTheme.accentLight),
                        title: const Text('Send Text / Clipboard'),
                        subtitle: const Text('Share a URL, note, or copied text'),
                        onTap: () {
                          Navigator.pop(ctx);
                          _showSendTextDialog(svc, [peer]);
                        },
                      ),
                      SwitchListTile(
                        secondary: Icon(
                          Icons.verified_user_outlined,
                          color: isTrusted
                              ? AppTheme.accentLight
                              : AppTheme.textSecondary,
                        ),
                        title: const Text('Auto-accept incoming files'),
                        subtitle: Text(
                          'Skip prompt when ${peer.deviceName} sends files',
                          style: const TextStyle(fontSize: 12),
                        ),
                        value: isTrusted,
                        activeThumbColor: AppTheme.accent,
                        onChanged: (enabled) {
                          svc.setPeerAutoAccept(peer.deviceId, enabled);
                          setSheetState(() {});
                        },
                      ),
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.link_off_rounded,
                            color: AppTheme.danger),
                        title: const Text(
                          'Disconnect',
                          style: TextStyle(color: AppTheme.danger),
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          svc.disconnectPeer(peer.deviceId);
                        },
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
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
          if (svc.initError != null) {
            return Scaffold(
              body: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.error_outline_rounded,
                          color: AppTheme.danger, size: 40),
                      const SizedBox(height: 12),
                      Text(
                        'Failed to start SwarmDrop: ${svc.initError}',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: AppTheme.textSecondary),
                      ),
                      const SizedBox(height: 16),
                      ElevatedButton(
                        onPressed: svc.initialize,
                        child: const Text('Retry'),
                      ),
                    ],
                  ),
                ),
              ),
            );
          }
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }

        final canSend = _canSend(svc);
        final sendTargetCount = _connectedTargets(svc).length;
        final hasIdlePeers = svc.peers.any((p) =>
            _peerState(svc, p.deviceId) == PeerConnectionState.idle);
        final showGroupToggle =
            svc.connectedPeers.length >= 2 || _groupSelectMode;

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
              IconButton(
                tooltip: Platform.isWindows
                    ? 'System tray & receive settings'
                    : 'Background & receive settings',
                onPressed: () => _showBackgroundSettingsSheet(svc),
                icon: const Icon(
                  Icons.settings_rounded,
                  color: AppTheme.textSecondary,
                  size: 21,
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 196),
                    child: Tooltip(
                      message: 'Edit device name',
                      child: Material(
                        color: AppTheme.surfaceAlt,
                        borderRadius: BorderRadius.circular(20),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(20),
                          onTap: () => _editDeviceName(svc),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 5),
                            decoration: BoxDecoration(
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
                                Flexible(
                                  child: Text(
                                    svc.deviceName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: AppTheme.textPrimary,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 5),
                                const Icon(
                                  Icons.edit_outlined,
                                  size: 12.5,
                                  color: AppTheme.textMuted,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          floatingActionButton: AnimatedOpacity(
            opacity: canSend ? 1.0 : 0.5,
            duration: const Duration(milliseconds: 180),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Tooltip(
                  message: 'Send text or clipboard',
                  child: Material(
                    color: AppTheme.surfaceAlt,
                    borderRadius: BorderRadius.circular(12),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: canSend
                          ? () => _showSendTextDialog(
                              svc, _connectedTargets(svc))
                          : null,
                      child: Container(
                        width: 46,
                        height: 46,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: AppTheme.border),
                        ),
                        child: Icon(
                          Icons.content_paste_go_rounded,
                          color: canSend
                              ? AppTheme.accentLight
                              : AppTheme.textMuted,
                          size: 19,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Tooltip(
                  message: 'Send folder',
                  child: Material(
                    color: AppTheme.surfaceAlt,
                    borderRadius: BorderRadius.circular(12),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: canSend ? () => _pickFolderAndSend(svc) : null,
                      child: Container(
                        width: 46,
                        height: 46,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: AppTheme.border),
                        ),
                        child: Icon(
                          Icons.drive_folder_upload_rounded,
                          color: canSend
                              ? AppTheme.accentLight
                              : AppTheme.textMuted,
                          size: 20,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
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
                      sendTargetCount >= 2
                          ? Icons.hub_rounded
                          : Icons.arrow_upward_rounded,
                      color: canSend ? Colors.white : AppTheme.textMuted,
                      size: 18,
                    ),
                    label: Text(
                      canSend
                          ? (svc.selectedTargetIds.isNotEmpty
                              ? 'Group Send ($sendTargetCount)'
                              : (sendTargetCount >= 2
                                  ? 'Send to all ($sendTargetCount)'
                                  : 'Send files'))
                          : 'Select device',
                      style: TextStyle(
                        color: canSend ? Colors.white : AppTheme.textMuted,
                        fontWeight: FontWeight.w600,
                        fontSize: 13.5,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          body: _wrapDesktopDrop(
            svc: svc,
            canSend: canSend,
            child: Stack(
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
                      const _UpdateBannerSlot(),
                      // Nearby devices section
                      _SectionHeader(
                        title: 'NEARBY DEVICES',
                        trailing: svc.peers.isEmpty
                            ? null
                            : Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (hasIdlePeers && svc.peers.length >= 2) ...[
                                    TextButton(
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 8, vertical: 2),
                                        minimumSize: Size.zero,
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      onPressed: svc.connectAllIdlePeers,
                                      child: const Text(
                                        'Pair All',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: AppTheme.accentLight,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                  ],
                                  if (showGroupToggle) ...[
                                    InkWell(
                                      borderRadius: BorderRadius.circular(10),
                                      onTap: () {
                                        setState(() {
                                          _groupSelectMode = !_groupSelectMode;
                                          if (!_groupSelectMode) {
                                            svc.clearSelectedTargets();
                                          }
                                        });
                                      },
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 8, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: _groupSelectMode
                                              ? AppTheme.accent
                                                  .withValues(alpha: 0.18)
                                              : AppTheme.surfaceAlt,
                                          borderRadius:
                                              BorderRadius.circular(10),
                                          border: Border.all(
                                            color: _groupSelectMode
                                                ? AppTheme.accentLight
                                                : AppTheme.border,
                                          ),
                                        ),
                                        child: Text(
                                          _groupSelectMode
                                              ? 'Done'
                                              : 'Group Select',
                                          style: TextStyle(
                                            color: _groupSelectMode
                                                ? AppTheme.accentLight
                                                : AppTheme.textSecondary,
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                  ],
                                  Container(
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
                                ],
                              ),
                      ),
                      if (_groupSelectMode && svc.connectedPeers.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                svc.selectedTargetIds.isEmpty
                                    ? 'Tap paired devices to pick targets (empty = all)'
                                    : '${svc.selectedTargetIds.length} selected — receivers swarm chunks P2P',
                                style: const TextStyle(
                                  color: AppTheme.textMuted,
                                  fontSize: 11.5,
                                ),
                              ),
                            ),
                            TextButton(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 2),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: svc.selectedTargetIds.length ==
                                      svc.connectedPeers.length
                                  ? svc.clearSelectedTargets
                                  : svc.selectAllConnectedTargets,
                              child: Text(
                                svc.selectedTargetIds.length ==
                                        svc.connectedPeers.length
                                    ? 'Clear'
                                    : 'Select All',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 8),
                      if (svc.peers.isEmpty)
                        const _EmptyPeersHint()
                      else
                        ...svc.peers.map((p) {
                          final peerState = _peerState(svc, p.deviceId);
                          final isConnected =
                              peerState == PeerConnectionState.connected;
                          final tileKey = _peerTileKeys.putIfAbsent(
                            p.deviceId,
                            GlobalKey.new,
                          );
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: PeerTile(
                              key: tileKey,
                              peer: p,
                              selected: svc.isTargetSelected(p.deviceId),
                              selectionMode: _groupSelectMode,
                              connectionState: peerState,
                              autoAccept: svc.isPeerAutoAccepted(p.deviceId),
                              dropHovered: _hoveredDropPeerId == p.deviceId,
                              onTap: () {
                                if (_groupSelectMode && isConnected) {
                                  svc.toggleTargetSelection(p.deviceId);
                                } else {
                                  _onSendPeerTap(svc, p);
                                }
                              },
                              onLongPress: isConnected
                                  ? () {
                                      setState(() => _groupSelectMode = true);
                                      svc.toggleTargetSelection(p.deviceId);
                                    }
                                  : null,
                            ),
                          );
                        }),
                      if (_isDesktop) ...[
                        const SizedBox(height: 6),
                        _DesktopDropHintBanner(
                          canSend: canSend,
                          isDragging: _draggingWindow,
                        ),
                      ],

                      // ── Recent Text / Link Snippets ──────────────────────────
                      ValueListenableBuilder<List<TextSnippetItem>>(
                        valueListenable: svc.snippetNotifier,
                        builder: (context, clips, _) {
                          if (clips.isEmpty) return const SizedBox.shrink();
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SizedBox(height: 22),
                              _SectionHeader(
                                title: 'RECENT CLIPS',
                                icon: Icons.content_paste_rounded,
                                iconColor: AppTheme.accentLight,
                                trailing: TextButton(
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 2),
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  onPressed: svc.clearSnippets,
                                  child: const Text(
                                    'Clear',
                                    style: TextStyle(fontSize: 11.5),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 8),
                              ...clips.take(5).map((clip) => _SnippetCard(
                                    clip: clip,
                                    onCopy: () {
                                      Clipboard.setData(
                                          ClipboardData(text: clip.text));
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        const SnackBar(
                                            content:
                                                Text('Copied to clipboard')),
                                      );
                                    },
                                    onDismiss: () => svc.removeSnippet(clip.id),
                                  )),
                            ],
                          );
                        },
                      ),

                      // ── Transfer sections (Sending & Receiving) ──────────────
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
                              .where(
                                  (s) => s.status == TransferStatus.completed)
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
                                      color: AppTheme.accent
                                          .withValues(alpha: 0.15),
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
                                ..._buildSessionWidgets(
                                    svc, sending, TransferDirection.sending),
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
                                ..._buildSessionWidgets(
                                    svc, receiving, TransferDirection.receiving),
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
                if (_draggingWindow && _hoveredDropPeerId == null)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: Container(
                        margin: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: AppTheme.accent.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: canSend
                                ? AppTheme.accentLight
                                : AppTheme.warning,
                            width: 2,
                          ),
                        ),
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 20, vertical: 14),
                            decoration: BoxDecoration(
                              color: AppTheme.surface.withValues(alpha: 0.95),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: AppTheme.border),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.drive_folder_upload_rounded,
                                  size: 32,
                                  color: canSend
                                      ? AppTheme.accentLight
                                      : AppTheme.warning,
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  canSend
                                      ? 'Drop files or folders to send'
                                      : 'Connect to a device first to send',
                                  style: const TextStyle(
                                    color: AppTheme.textPrimary,
                                    fontWeight: FontWeight.w600,
                                    fontSize: 14,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  PeerInfo? _peerAtGlobalPosition(Offset globalPos, List<PeerInfo> peers) {
    for (final peer in peers) {
      final ctx = _peerTileKeys[peer.deviceId]?.currentContext;
      final box = ctx?.findRenderObject() as RenderBox?;
      if (box != null && box.attached) {
        final local = box.globalToLocal(globalPos);
        if (box.paintBounds.contains(local)) {
          return peer;
        }
      }
    }
    return null;
  }

  Widget _wrapDesktopDrop({
    required TransferService svc,
    required bool canSend,
    required Widget child,
  }) {
    if (!_isDesktop) return child;
    return DropTarget(
      onDragEntered: (details) {
        final peer = _peerAtGlobalPosition(details.globalPosition, svc.peers);
        final nextPeerId = (peer != null &&
                _peerState(svc, peer.deviceId) == PeerConnectionState.connected)
            ? peer.deviceId
            : null;
        setState(() {
          _draggingWindow = true;
          _hoveredDropPeerId = nextPeerId;
        });
      },
      onDragUpdated: (details) {
        final peer = _peerAtGlobalPosition(details.globalPosition, svc.peers);
        final nextPeerId = (peer != null &&
                _peerState(svc, peer.deviceId) == PeerConnectionState.connected)
            ? peer.deviceId
            : null;
        if (nextPeerId != _hoveredDropPeerId || !_draggingWindow) {
          setState(() {
            _draggingWindow = true;
            _hoveredDropPeerId = nextPeerId;
          });
        }
      },
      onDragExited: (_) => setState(() {
        _draggingWindow = false;
        _hoveredDropPeerId = null;
      }),
      onDragDone: (details) async {
        final droppedPeer =
            _peerAtGlobalPosition(details.globalPosition, svc.peers);
        setState(() {
          _draggingWindow = false;
          _hoveredDropPeerId = null;
        });
        final paths = details.files
            .map((f) => f.path)
            .where((path) => path.isNotEmpty)
            .toList();
        if (paths.isEmpty) return;

        if (droppedPeer != null) {
          if (_peerState(svc, droppedPeer.deviceId) !=
              PeerConnectionState.connected) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                      'Connect to ${droppedPeer.deviceName} first to drop files here.'),
                ),
              );
            }
            return;
          }
          await _sendDroppedPaths(svc, paths, [droppedPeer]);
          return;
        }

        await _sendDroppedPaths(svc, paths, _connectedTargets(svc));
      },
      child: child,
    );
  }

  Future<void> _editDeviceName(TransferService svc) async {
    final result = await showDialog<String>(
      context: context,
      builder: (_) => EditDeviceNameDialog(
        currentName: svc.deviceName,
        defaultName: svc.defaultDeviceName,
      ),
    );
    if (result == null) return;
    await svc.setDeviceName(result.isEmpty ? null : result);
  }

  void _showBackgroundSettingsSheet(TransferService svc) {
    final upd = Provider.of<UpdateService?>(context, listen: false);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final isWin = Platform.isWindows;
          return SafeArea(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: AppTheme.border,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    const Text(
                      'Background & Receive Settings',
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontWeight: FontWeight.w600,
                        fontSize: 16,
                      ),
                    ),
                    const SizedBox(height: 10),
                    const Divider(),
                    ListTile(
                      leading: const Icon(
                        Icons.badge_outlined,
                        color: AppTheme.accentLight,
                      ),
                      title: const Text('Device Name'),
                      subtitle: Text(
                        svc.hasCustomDeviceName
                            ? '${svc.deviceName} · Default: ${svc.defaultDeviceName}'
                            : '${svc.deviceName} (default)',
                        style: const TextStyle(fontSize: 12),
                      ),
                      trailing: const Icon(
                        Icons.edit_outlined,
                        size: 18,
                        color: AppTheme.textSecondary,
                      ),
                      onTap: () async {
                        await _editDeviceName(svc);
                        if (ctx.mounted) setSheetState(() {});
                      },
                    ),
                    SwitchListTile(
                      secondary: Icon(
                        isWin
                            ? Icons.picture_in_picture_alt_rounded
                            : Icons.notifications_active_outlined,
                        color: svc.backgroundModeEnabled
                            ? AppTheme.accentLight
                            : AppTheme.textSecondary,
                      ),
                      title: Text(
                        isWin
                            ? 'System Tray Icon'
                            : 'Background Foreground Service',
                      ),
                      subtitle: Text(
                        isWin
                            ? 'Show a quick-status icon in the tray while running (closing exits SwarmDrop)'
                            : 'Keeps transfers alive when switching apps (closing stops it)',
                        style: const TextStyle(fontSize: 12),
                      ),
                      value: svc.backgroundModeEnabled,
                      activeThumbColor: AppTheme.accent,
                      onChanged: (enabled) {
                        svc.setBackgroundMode(enabled);
                        setSheetState(() {});
                      },
                    ),
                    SwitchListTile(
                      secondary: Icon(
                        Icons.download_rounded,
                        color: svc.receiveModeEnabled
                            ? AppTheme.success
                            : AppTheme.textSecondary,
                      ),
                      title: const Text('Allow Incoming Files'),
                      subtitle: const Text(
                        'Accept file offers from nearby devices',
                        style: TextStyle(fontSize: 12),
                      ),
                      value: svc.receiveModeEnabled,
                      activeThumbColor: AppTheme.accent,
                      onChanged: (enabled) {
                        svc.setReceiveMode(enabled);
                        setSheetState(() {});
                      },
                    ),
                    SwitchListTile(
                      secondary: Icon(
                        svc.encryptFileTransfers
                            ? Icons.lock_outline_rounded
                            : Icons.bolt_rounded,
                        color: svc.encryptFileTransfers
                            ? AppTheme.success
                            : AppTheme.accentLight,
                      ),
                      title: const Text('Encrypt File Transfers (TLS)'),
                      subtitle: Text(
                        svc.encryptFileTransfers
                            ? 'Encrypted end-to-end (recommended on public Wi-Fi)'
                            : 'Fast LAN mode (direct TCP · ~3× faster on trusted Wi-Fi)',
                        style: const TextStyle(fontSize: 12),
                      ),
                      value: svc.encryptFileTransfers,
                      activeThumbColor: AppTheme.accent,
                      onChanged: (enabled) async {
                        await svc.setEncryptFileTransfers(enabled);
                        if (ctx.mounted) setSheetState(() {});
                      },
                    ),
                    if (svc.localCertFingerprint.isNotEmpty) ...[
                      const Divider(),
                      ListTile(
                        leading: const Icon(
                          Icons.verified_user_outlined,
                          color: AppTheme.success,
                        ),
                        title: const Text('Device TLS Fingerprint'),
                        subtitle: Text(
                          TlsIdentity.formatShortFingerprint(
                              svc.localCertFingerprint),
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppTheme.success,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                    if (upd != null) ...[
                      const Divider(),
                      AnimatedBuilder(
                        animation: upd,
                        builder: (context, _) {
                          final subtitle = switch (upd.status) {
                            UpdateStatus.checking => 'Checking GitHub Releases…',
                            UpdateStatus.available =>
                              '${upd.latestRelease?.tagName ?? 'New version'} available',
                            UpdateStatus.downloading =>
                              'Downloading update ${(upd.downloadProgress * 100).round()}%…',
                            UpdateStatus.readyToInstall =>
                              upd.statusDetail ?? 'Update ready to install',
                            UpdateStatus.upToDate =>
                              upd.statusDetail ?? 'Up to date (v${upd.currentVersion})',
                            UpdateStatus.error =>
                              upd.errorMessage ?? 'Update check failed',
                            UpdateStatus.idle =>
                              'Installed: v${upd.currentVersion} · Tap to check GitHub',
                          };
                          return ListTile(
                            leading: Icon(
                              upd.hasUpdate
                                  ? Icons.system_update_rounded
                                  : Icons.update_rounded,
                              color: upd.hasUpdate
                                  ? AppTheme.accentLight
                                  : AppTheme.textSecondary,
                            ),
                            title: const Text('App Updates'),
                            subtitle: Text(
                              subtitle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: upd.status == UpdateStatus.error
                                    ? AppTheme.danger
                                    : (upd.hasUpdate
                                        ? AppTheme.accentLight
                                        : AppTheme.textSecondary),
                              ),
                            ),
                            trailing: upd.status == UpdateStatus.checking
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2),
                                  )
                                : (upd.status == UpdateStatus.downloading
                                    ? Text(
                                        '${(upd.downloadProgress * 100).round()}%',
                                        style: const TextStyle(
                                          color: AppTheme.accentLight,
                                          fontWeight: FontWeight.w600,
                                          fontSize: 12,
                                        ),
                                      )
                                    : TextButton(
                                        onPressed: upd.hasUpdate
                                            ? () => upd.downloadAndInstallUpdate()
                                            : () => upd.checkForUpdates(
                                                silent: false),
                                        child: Text(
                                          upd.hasUpdate ? 'Update' : 'Check',
                                        ),
                                      )),
                            onTap: upd.status == UpdateStatus.checking ||
                                    upd.status == UpdateStatus.downloading
                                ? null
                                : () {
                                    if (upd.hasUpdate) {
                                      upd.downloadAndInstallUpdate();
                                    } else {
                                      upd.checkForUpdates(silent: false);
                                    }
                                  },
                          );
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  List<Widget> _buildSessionWidgets(
    TransferService svc,
    List<TransferSession> list,
    TransferDirection direction,
  ) {
    final byBatch = <String, List<TransferSession>>{};
    for (final s in list) {
      final bId = s.manifest.batchId;
      if (bId != null && bId.isNotEmpty) {
        byBatch.putIfAbsent(bId, () => []).add(s);
      }
    }

    final renderedBatches = <String>{};
    final widgets = <Widget>[];
    for (final s in list) {
      final bId = s.manifest.batchId;
      if (bId != null &&
          bId.isNotEmpty &&
          (byBatch[bId]?.length ?? 0) >= 2) {
        if (!renderedBatches.add(bId)) continue;
        final batchSessions = byBatch[bId]!;
        final key = '${direction.name}:$bId';
        final expanded = _expandedBatches.contains(key) ||
            batchSessions.length <= 3;
        widgets.add(_BatchGroupCard(
          key: ValueKey('batch_$key'),
          batchId: bId,
          direction: direction,
          sessions: batchSessions,
          expanded: expanded,
          formatBytes: _formatBytes,
          onToggleExpand: () => setState(() {
            if (expanded) {
              _expandedBatches.remove(key);
            } else {
              _expandedBatches.add(key);
            }
          }),
          onPauseAll: () => svc.pauseBatch(bId, direction),
          onResumeAll: () => svc.resumeBatch(bId, direction),
          onCancelAll: () => svc.cancelBatch(bId, direction),
        ));
      } else {
        widgets.add(TransferProgressCard(
          key: ValueKey(s.manifest.transferId),
          session: s,
        ));
      }
    }
    return widgets;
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

class _SnippetCard extends StatelessWidget {
  final TextSnippetItem clip;
  final VoidCallback onCopy;
  final VoidCallback onDismiss;

  const _SnippetCard({
    required this.clip,
    required this.onCopy,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: AppTheme.accent.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              clip.isUrl ? Icons.link_rounded : Icons.notes_rounded,
              color: AppTheme.accentLight,
              size: 17,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        clip.isOutgoing
                            ? 'Sent clip'
                            : 'From ${clip.senderName}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: AppTheme.textMuted,
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    if (clip.isUrl)
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: AppTheme.accent.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          'URL',
                          style: TextStyle(
                            color: AppTheme.accentLight,
                            fontSize: 9.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  clip.text,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppTheme.cardTextPrimary,
                    fontSize: 13,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          InkWell(
            onTap: onCopy,
            borderRadius: BorderRadius.circular(6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              decoration: BoxDecoration(
                color: AppTheme.accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.copy_rounded,
                      color: AppTheme.accentLight, size: 13),
                  SizedBox(width: 4),
                  Text(
                    'Copy',
                    style: TextStyle(
                      color: AppTheme.accentLight,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          InkWell(
            onTap: onDismiss,
            borderRadius: BorderRadius.circular(6),
            child: Container(
              padding: const EdgeInsets.all(5),
              decoration: BoxDecoration(
                color: AppTheme.surfaceAlt,
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Icon(Icons.close_rounded,
                  color: AppTheme.textMuted, size: 14),
            ),
          ),
        ],
      ),
    );
  }
}

class _BatchGroupCard extends StatelessWidget {
  final String batchId;
  final TransferDirection direction;
  final List<TransferSession> sessions;
  final bool expanded;
  final String Function(int bytes) formatBytes;
  final VoidCallback onToggleExpand;
  final VoidCallback onPauseAll;
  final VoidCallback onResumeAll;
  final VoidCallback onCancelAll;

  const _BatchGroupCard({
    super.key,
    required this.batchId,
    required this.direction,
    required this.sessions,
    required this.expanded,
    required this.formatBytes,
    required this.onToggleExpand,
    required this.onPauseAll,
    required this.onResumeAll,
    required this.onCancelAll,
  });

  @override
  Widget build(BuildContext context) {
    int totalBytes = 0;
    int transferredBytes = 0;
    double speedSum = 0;
    bool anyActive = false;
    bool anyPaused = false;
    int activeOrPausedDone = 0;

    for (final s in sessions) {
      totalBytes += s.manifest.fileSize;
      transferredBytes += s.bytesTransferred;
      if (s.status == TransferStatus.transferring ||
          s.status == TransferStatus.negotiating) {
        anyActive = true;
        speedSum += s.bytesPerSecond;
      } else if (s.status == TransferStatus.paused ||
          s.status == TransferStatus.failed) {
        anyPaused = true;
      } else if (s.status == TransferStatus.completed) {
        activeOrPausedDone++;
      }
    }

    final totalCount = sessions.first.manifest.batchCount ?? sessions.length;
    final progress = totalBytes > 0 ? (transferredBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
    final speedLabel = speedSum >= 1024 ? ' · ${formatBytes(speedSum.round())}/s' : '';

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 5),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.accent.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              InkWell(
                onTap: onToggleExpand,
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    color: AppTheme.accentLight,
                    size: 20,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Batch ($totalCount files)',
                      style: const TextStyle(
                        color: AppTheme.cardTextPrimary,
                        fontWeight: FontWeight.w600,
                        fontSize: 13.5,
                      ),
                    ),
                    Text(
                      '${formatBytes(transferredBytes)} of ${formatBytes(totalBytes)}$speedLabel'
                      '${activeOrPausedDone > 0 ? ' · $activeOrPausedDone done' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: AppTheme.textMuted,
                        fontSize: 11.5,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              Text(
                '${(progress * 100).toStringAsFixed(0)}%',
                style: const TextStyle(
                  color: AppTheme.accentLight,
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 8),
              if (anyActive)
                InkWell(
                  onTap: onPauseAll,
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: AppTheme.surfaceAlt,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: AppTheme.border),
                    ),
                    child: const Icon(Icons.pause_rounded,
                        color: AppTheme.textSecondary, size: 15),
                  ),
                )
              else if (anyPaused)
                InkWell(
                  onTap: onResumeAll,
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: AppTheme.accent.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Icon(Icons.play_arrow_rounded,
                        color: AppTheme.accentLight, size: 15),
                  ),
                ),
              const SizedBox(width: 6),
              InkWell(
                onTap: onCancelAll,
                borderRadius: BorderRadius.circular(6),
                child: Container(
                  padding: const EdgeInsets.all(5),
                  decoration: BoxDecoration(
                    color: AppTheme.danger.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Icon(Icons.close_rounded,
                      color: AppTheme.danger, size: 15),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 4,
              valueColor: const AlwaysStoppedAnimation<Color>(AppTheme.accent),
              backgroundColor: AppTheme.surfaceAlt,
            ),
          ),
          if (expanded) ...[
            const SizedBox(height: 8),
            ...sessions.map((s) => TransferProgressCard(
                  key: ValueKey(s.manifest.transferId),
                  session: s,
                )),
          ],
        ],
      ),
    );
  }
}

class SendTextDialog extends StatefulWidget {
  final String targetLabel;

  const SendTextDialog({super.key, required this.targetLabel});

  @override
  State<SendTextDialog> createState() => _SendTextDialogState();
}

class _SendTextDialogState extends State<SendTextDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _pasteFromClipboard() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final clipText = clip?.text;
    if (!mounted || clipText == null || clipText.isEmpty) return;
    _controller.text = clipText;
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      title: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: AppTheme.accent.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Icon(Icons.content_paste_go_rounded,
                color: AppTheme.accent, size: 19),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'Send Text to ${widget.targetLabel}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w600,
                color: AppTheme.cardTextPrimary,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _controller,
              maxLines: 5,
              minLines: 3,
              autofocus: true,
              style: const TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 13.5,
              ),
              decoration: InputDecoration(
                hintText: 'Type or paste a link, note, or snippet…',
                hintStyle: const TextStyle(color: AppTheme.textMuted),
                filled: true,
                fillColor: AppTheme.surfaceAlt,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: const BorderSide(color: AppTheme.border),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: const BorderSide(color: AppTheme.border),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: const BorderSide(color: AppTheme.accent),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _pasteFromClipboard,
                icon: const Icon(Icons.content_paste_rounded, size: 15),
                label: const Text('Paste from clipboard'),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            FocusScope.of(context).unfocus();
            Navigator.pop(context);
          },
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: () {
            final text = _controller.text.trim();
            if (text.isEmpty) return;
            FocusScope.of(context).unfocus();
            Navigator.pop(context, text);
          },
          child: const Text('Send Text'),
        ),
      ],
    );
  }
}

class EditDeviceNameDialog extends StatefulWidget {
  final String currentName;
  final String defaultName;

  const EditDeviceNameDialog({
    super.key,
    required this.currentName,
    required this.defaultName,
  });

  @override
  State<EditDeviceNameDialog> createState() => _EditDeviceNameDialogState();
}

class _EditDeviceNameDialogState extends State<EditDeviceNameDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.currentName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    final cleaned = TransferService.sanitizeDeviceName(_controller.text);
    if (cleaned.isEmpty) return;
    FocusScope.of(context).unfocus();
    Navigator.pop(context, cleaned);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppTheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: AppTheme.border),
      ),
      title: const Row(
        children: [
          Icon(Icons.badge_outlined, color: AppTheme.accentLight, size: 20),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              'Device Name',
              style: TextStyle(fontSize: 16),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 360,
        child: ValueListenableBuilder<TextEditingValue>(
          valueListenable: _controller,
          builder: (context, value, _) {
            final trimmed = TransferService.sanitizeDeviceName(value.text);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _controller,
                  maxLength: TransferService.maxDeviceNameLength,
                  autofocus: true,
                  textCapitalization: TextCapitalization.words,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _save(),
                  style: const TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 14,
                  ),
                  decoration: InputDecoration(
                    hintText: widget.defaultName,
                    hintStyle: const TextStyle(color: AppTheme.textMuted),
                    helperText:
                        'Shown to nearby devices on Wi-Fi (Default: ${widget.defaultName})',
                    helperMaxLines: 2,
                    helperStyle: const TextStyle(
                      color: AppTheme.textMuted,
                      fontSize: 11.5,
                    ),
                    filled: true,
                    fillColor: AppTheme.surfaceAlt,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: const BorderSide(color: AppTheme.border),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: const BorderSide(color: AppTheme.border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: const BorderSide(color: AppTheme.accent),
                    ),
                  ),
                ),
                if (trimmed.isEmpty)
                  const Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: Text(
                      'Enter a non-empty device name or tap Reset.',
                      style: TextStyle(color: AppTheme.warning, fontSize: 11.5),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
      actions: [
        if (widget.currentName != widget.defaultName)
          TextButton(
            onPressed: () {
              FocusScope.of(context).unfocus();
              Navigator.pop(context, '');
            },
            child: const Text('Reset to default'),
          ),
        TextButton(
          onPressed: () {
            FocusScope.of(context).unfocus();
            Navigator.pop(context);
          },
          child: const Text('Cancel'),
        ),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _controller,
          builder: (context, value, _) {
            final valid =
                TransferService.sanitizeDeviceName(value.text).isNotEmpty;
            return ElevatedButton(
              onPressed: valid ? _save : null,
              child: const Text('Save'),
            );
          },
        ),
      ],
    );
  }
}

class _DesktopDropHintBanner extends StatelessWidget {
  final bool canSend;
  final bool isDragging;

  const _DesktopDropHintBanner({
    required this.canSend,
    required this.isDragging,
  });

  @override
  Widget build(BuildContext context) {
    final borderColor = isDragging
        ? AppTheme.accentLight
        : (canSend
            ? AppTheme.accent.withValues(alpha: 0.3)
            : AppTheme.border);
    final bgColor = isDragging
        ? AppTheme.accent.withValues(alpha: 0.1)
        : (canSend
            ? AppTheme.accent.withValues(alpha: 0.04)
            : AppTheme.surface.withValues(alpha: 0.7));
    final iconColor = isDragging || canSend
        ? AppTheme.accentLight
        : AppTheme.textMuted;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: iconColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              Icons.drive_folder_upload_rounded,
              color: iconColor,
              size: 16,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  canSend
                      ? 'Drag & drop files or folders to send'
                      : 'Drag & drop supported on Windows',
                  style: TextStyle(
                    color: canSend
                        ? AppTheme.textPrimary
                        : AppTheme.textSecondary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  canSend
                      ? 'Drop onto a paired device tile or anywhere in this window.'
                      : 'Pair with a device above, then drop files or folders right into this window.',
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
    );
  }
}

class _UpdateBannerSlot extends StatelessWidget {
  const _UpdateBannerSlot();

  @override
  Widget build(BuildContext context) {
    final upd = Provider.of<UpdateService?>(context);
    if (upd == null || !upd.showHomeBanner) {
      return const SizedBox.shrink();
    }

    final release = upd.latestRelease;
    final tag = release?.tagName ?? '';
    final isDownloading = upd.status == UpdateStatus.downloading;
    final isError = upd.status == UpdateStatus.error;
    final isReady = upd.status == UpdateStatus.readyToInstall;
    final accent = isError ? AppTheme.danger : AppTheme.accentLight;

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: accent.withValues(alpha: 0.4),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  isError
                      ? Icons.error_outline_rounded
                      : Icons.system_update_rounded,
                  color: accent,
                  size: 18,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isDownloading
                          ? 'Downloading SwarmDrop $tag…'
                          : (isReady
                              ? 'Update $tag ready'
                              : (isError
                                  ? 'Update failed'
                                  : 'SwarmDrop $tag available')),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      isError
                          ? (upd.errorMessage ?? 'Could not install update')
                          : (isDownloading
                              ? '${(upd.downloadProgress * 100).round()}% complete'
                              : (upd.statusDetail ??
                                  'Tap Update to download & install')),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: isError
                            ? AppTheme.danger
                            : AppTheme.textSecondary,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
              if (!isDownloading) ...[
                TextButton(
                  style: TextButton.styleFrom(
                    backgroundColor: accent.withValues(alpha: 0.15),
                    foregroundColor: accent,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 6),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: isReady
                      ? upd.openReleasePage
                      : upd.downloadAndInstallUpdate,
                  child: Text(
                    isError ? 'Retry' : (isReady ? 'Open Release' : 'Update'),
                    style: const TextStyle(
                        fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: 'Dismiss',
                  constraints: const BoxConstraints(),
                  padding: const EdgeInsets.all(4),
                  onPressed: upd.dismissBanner,
                  icon: const Icon(
                    Icons.close_rounded,
                    size: 16,
                    color: AppTheme.textMuted,
                  ),
                ),
              ],
            ],
          ),
          if (isDownloading) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: upd.downloadProgress > 0 ? upd.downloadProgress : null,
                minHeight: 4,
                valueColor: const AlwaysStoppedAnimation<Color>(
                    AppTheme.accentLight),
                backgroundColor: AppTheme.surfaceAlt,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
