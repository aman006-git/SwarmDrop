import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:provider/provider.dart';

import '../../core/models/transfer_session.dart';
import '../../services/transfer_service.dart';
import '../theme/app_theme.dart';
import 'swarm_visualizer_sheet.dart';

class TransferProgressCard extends StatefulWidget {
  final TransferSession session;

  const TransferProgressCard({super.key, required this.session});

  @override
  State<TransferProgressCard> createState() => _TransferProgressCardState();
}

class _TransferProgressCardState extends State<TransferProgressCard> {
  /// True for 600 ms after any action button tap to prevent gesture leaking
  /// into a newly-drawn button that replaces the tapped one (e.g. Pause → Resume).
  bool _busy = false;

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    final i = (log(bytes) / log(1024)).floor().clamp(0, units.length - 1);
    final val = bytes / pow(1024, i);
    return '${val.toStringAsFixed(val < 10 && i > 0 ? 1 : 0)} ${units[i]}';
  }

  String _formatSpeed(double bytesPerSecond) {
    if (bytesPerSecond < 1024) return '';
    return '${_formatBytes(bytesPerSecond.round())}/s';
  }

  String _formatEta(Duration eta) {
    if (eta.inHours >= 1) {
      final h = eta.inHours;
      final m = eta.inMinutes.remainder(60);
      return '${h}h ${m}m left';
    }
    if (eta.inMinutes >= 1) {
      final m = eta.inMinutes;
      final s = eta.inSeconds.remainder(60);
      return '${m}m ${s}s left';
    }
    return '${eta.inSeconds}s left';
  }

  String _subtitleText(TransferSession session) {
    final m = session.manifest;
    final base =
        '${_formatBytes(session.bytesTransferred)} of ${_formatBytes(m.fileSize)}';
    if (session.status != TransferStatus.transferring) return base;
    final speed = _formatSpeed(session.bytesPerSecond);
    final eta = session.eta;
    if (speed.isEmpty) return base;
    if (eta != null && eta.inSeconds > 0) {
      return '$base · $speed · ${_formatEta(eta)}';
    }
    return '$base · $speed';
  }

  void _openFile() async {
    final path = widget.session.savePath;
    if (path.isEmpty) return;
    final file = File(path);
    if (!await file.exists()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('File does not exist on disk')),
        );
      }
      return;
    }
    final result = await OpenFilex.open(path);
    if (result.type != ResultType.done && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.message.isNotEmpty
                ? result.message
                : 'Unable to open file',
          ),
        ),
      );
    }
  }

  /// Runs [action] and then sets _busy for 600 ms so subsequent button
  /// renders in the same gesture cycle cannot fire their onTap immediately.
  void _act(VoidCallback action) {
    if (_busy) return;
    setState(() => _busy = true);
    action();
    Future.delayed(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _busy = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final m = session.manifest;
    final isSending = session.direction == TransferDirection.sending;
    final pct = (session.progress * 100).clamp(0, 100);
    final isActive = session.status == TransferStatus.transferring ||
        session.status == TransferStatus.negotiating;
    final isPaused = session.status == TransferStatus.paused;
    final isFailed = session.status == TransferStatus.failed;
    final isCompleted = session.status == TransferStatus.completed;

    final cardColor = isFailed
        ? AppTheme.danger.withValues(alpha: 0.05)
        : (isPaused
            ? AppTheme.warning.withValues(alpha: 0.05)
            : AppTheme.surface);
    final progressColor = isFailed
        ? AppTheme.danger
        : (isPaused
            ? AppTheme.warning
            : (isCompleted
                ? AppTheme.success
                : (isSending ? AppTheme.accent : AppTheme.accentLight)));

    void openVisualizer() {
      SwarmVisualizerSheet.show(context, transferId: m.transferId);
    }

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 5),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(12),
        border: isFailed
            ? Border.all(
                color: AppTheme.danger.withValues(alpha: 0.45), width: 1.0)
            : (isPaused
                ? Border.all(
                    color: AppTheme.warning.withValues(alpha: 0.4), width: 1.0)
                : Border.all(color: AppTheme.border, width: 1.0)),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: openVisualizer,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
          Row(
            children: [
              // Minimal icon container
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: progressColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  isFailed
                      ? Icons.error_outline_rounded
                      : (isPaused
                          ? (session.userPaused
                              ? Icons.pause_rounded
                              : Icons.wifi_off_rounded)
                          : (isSending
                              ? Icons.arrow_upward_rounded
                              : Icons.arrow_downward_rounded)),
                  color: progressColor,
                  size: 16,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (m.relativePath.isNotEmpty &&
                        m.relativePath.contains('/') &&
                        m.relativePath != m.fileName) ...[
                      Text(
                        m.relativePath.substring(
                            0, m.relativePath.lastIndexOf('/')),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: AppTheme.accentLight,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            m.fileName,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                              color: AppTheme.cardTextPrimary,
                              letterSpacing: -0.2,
                            ),
                          ),
                        ),
                        if ((isSending && session.targetPeerIds.length >= 2) ||
                            session.swarmPeerCount >= 2) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1.5),
                            decoration: BoxDecoration(
                              color: AppTheme.accent.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.hub_rounded,
                                  size: 10,
                                  color: AppTheme.accentLight,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  'Swarm · ${isSending && session.targetPeerIds.length > session.swarmPeerCount ? session.targetPeerIds.length : session.swarmPeerCount}',
                                  style: const TextStyle(
                                    color: AppTheme.accentLight,
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _subtitleText(session),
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
              const SizedBox(width: 8),
              Text(
                '${pct.toStringAsFixed(0)}%',
                style: TextStyle(
                  color: progressColor,
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              IgnorePointer(
                ignoring: _busy,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isActive) ...[
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: () => _act(() {
                          final svc = Provider.of<TransferService>(context,
                              listen: false);
                          svc.pauseTransfer(m.transferId);
                        }),
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.all(5),
                          decoration: BoxDecoration(
                            color: AppTheme.surfaceAlt,
                            borderRadius: BorderRadius.circular(6),
                            border:
                                Border.all(color: AppTheme.border, width: 1),
                          ),
                          child: const Icon(
                            Icons.pause_rounded,
                            color: AppTheme.textSecondary,
                            size: 16,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      InkWell(
                        onTap: () => _act(() {
                          final svc = Provider.of<TransferService>(context,
                              listen: false);
                          svc.cancelTransfer(m.transferId);
                        }),
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.all(5),
                          decoration: BoxDecoration(
                            color: AppTheme.danger.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Icon(
                            Icons.close_rounded,
                            color: AppTheme.danger,
                            size: 16,
                          ),
                        ),
                      ),
                    ] else if (isPaused || isFailed) ...[
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: () => _act(() {
                          final svc = Provider.of<TransferService>(context,
                              listen: false);
                          svc.resumeTransfer(m.transferId);
                        }),
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: AppTheme.accent.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color:
                                  AppTheme.accentLight.withValues(alpha: 0.3),
                              width: 1,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.play_arrow_rounded,
                                color: AppTheme.accentLight,
                                size: 15,
                              ),
                              const SizedBox(width: 3),
                              Text(
                                isFailed ? 'Retry' : 'Resume',
                                style: const TextStyle(
                                  color: AppTheme.accentLight,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      InkWell(
                        onTap: () => _act(() {
                          final svc = Provider.of<TransferService>(context,
                              listen: false);
                          if (isFailed) {
                            svc.dismissTransfer(m.transferId);
                          } else {
                            svc.cancelTransfer(m.transferId);
                          }
                        }),
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.all(5),
                          decoration: BoxDecoration(
                            color: AppTheme.surfaceAlt,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Icon(
                            Icons.close_rounded,
                            color: AppTheme.textMuted,
                            size: 16,
                          ),
                        ),
                      ),
                    ] else if (isCompleted) ...[
                      const SizedBox(width: 8),
                      if (!isSending) ...[
                        TextButton.icon(
                          onPressed: () => _openFile(),
                          style: TextButton.styleFrom(
                            backgroundColor:
                                AppTheme.accent.withValues(alpha: 0.12),
                            foregroundColor: AppTheme.accent,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(6)),
                          ),
                          icon: const Icon(Icons.folder_open_rounded, size: 14),
                          label: const Text(
                            'Open',
                            style: TextStyle(
                                fontSize: 11.5, fontWeight: FontWeight.w600),
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      InkWell(
                        onTap: () => _act(() {
                          final svc = Provider.of<TransferService>(context,
                              listen: false);
                          svc.dismissTransfer(m.transferId);
                        }),
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.all(5),
                          decoration: BoxDecoration(
                            color: AppTheme.surfaceAlt,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Icon(
                            Icons.close_rounded,
                            color: AppTheme.textMuted,
                            size: 16,
                          ),
                        ),
                      ),
                    ] else ...[
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: () => _act(() {
                          final svc = Provider.of<TransferService>(context,
                              listen: false);
                          svc.cancelTransfer(m.transferId);
                        }),
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.all(5),
                          decoration: BoxDecoration(
                            color: AppTheme.surfaceAlt,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Icon(
                            Icons.close_rounded,
                            color: AppTheme.textMuted,
                            size: 16,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          if (isFailed) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: AppTheme.danger.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                children: [
                  Icon(Icons.error_outline_rounded,
                      size: 13, color: AppTheme.danger.withValues(alpha: 0.9)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      session.errorMessage ?? 'Transfer failed — tap Retry',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppTheme.danger.withValues(alpha: 0.95),
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ] else if (isPaused) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: AppTheme.warning.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                children: [
                  Icon(
                      session.userPaused
                          ? Icons.pause_circle_outline_rounded
                          : Icons.wifi_off_rounded,
                      size: 13,
                      color: AppTheme.warning.withValues(alpha: 0.9)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      session.userPaused
                          ? 'Transfer paused — tap Resume to continue'
                          : 'Connection interrupted — tap Resume to retry',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppTheme.warning.withValues(alpha: 0.95),
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: session.progress.clamp(0, 1),
              minHeight: 4,
              valueColor: AlwaysStoppedAnimation<Color>(progressColor),
              backgroundColor: AppTheme.surfaceAlt,
            ),
          ),
          if (m.chunkCount > 0) ...[
            const SizedBox(height: 7),
            Row(
              children: [
                Expanded(
                  child: Text(
                    session.bytesFromRelayPeers > 0
                        ? '${session.completedChunkCount}/${m.chunkCount} chunks · ${(session.p2pOffloadRatio * 100).round()}% P2P offload'
                        : '${session.completedChunkCount}/${m.chunkCount} chunks',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: session.bytesFromRelayPeers > 0
                          ? AppTheme.success
                          : AppTheme.textMuted,
                      fontSize: 10.5,
                      fontWeight: session.bytesFromRelayPeers > 0
                          ? FontWeight.w600
                          : FontWeight.w500,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.hub_rounded,
                      size: 11.5,
                      color: AppTheme.accentLight,
                    ),
                    SizedBox(width: 4),
                    Text(
                      'Swarm View',
                      style: TextStyle(
                        color: AppTheme.accentLight,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    SizedBox(width: 1),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 13,
                      color: AppTheme.accentLight,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ],
      ),
          ),
        ),
      ),
    );
  }
}
