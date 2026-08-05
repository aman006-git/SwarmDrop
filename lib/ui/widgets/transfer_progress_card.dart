import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:provider/provider.dart';

import '../../core/models/transfer_session.dart';
import '../../services/transfer_service.dart';
import '../theme/app_theme.dart';

class TransferProgressCard extends StatelessWidget {
  final TransferSession session;

  const TransferProgressCard({super.key, required this.session});

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    final i = (log(bytes) / log(1024)).floor().clamp(0, units.length - 1);
    final val = bytes / pow(1024, i);
    return '${val.toStringAsFixed(val < 10 && i > 0 ? 1 : 0)} ${units[i]}';
  }

  void _openFile(BuildContext context) async {
    final path = session.savePath;
    if (path.isEmpty) return;
    final file = File(path);
    if (!await file.exists()) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('File does not exist on disk')),
        );
      }
      return;
    }
    await OpenFilex.open(path);
  }

  @override
  Widget build(BuildContext context) {
    final m = session.manifest;
    final isSending = session.direction == TransferDirection.sending;
    final pct = (session.progress * 100).clamp(0, 100);
    final isActive = session.status == TransferStatus.transferring ||
        session.status == TransferStatus.negotiating;
    final isPaused = session.status == TransferStatus.paused;
    final isCompleted = session.status == TransferStatus.completed;

    // Paused (connection lost) uses an amber warning palette.
    final cardColor = isPaused
        ? Colors.amber.withValues(alpha: 0.08)
        : AppTheme.surface;
    final progressColor =
        isPaused ? Colors.amber.shade600 : AppTheme.accent;

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(14),
        border: isPaused
            ? Border.all(color: Colors.amber.withValues(alpha: 0.4))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isPaused
                    ? Icons.wifi_off_rounded
                    : (isSending
                        ? Icons.upload_rounded
                        : Icons.download_rounded),
                color: progressColor,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  m.fileName,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
                ),
              ),
              Text(
                '${pct.toStringAsFixed(0)}%',
                style: TextStyle(
                  color: progressColor,
                  fontWeight: FontWeight.w700,
                  fontSize: 15,
                ),
              ),
              // Show cancel (discard) button for both active and paused sessions.
              if (isActive || isPaused) ...[
                const SizedBox(width: 8),
                InkWell(
                  onTap: () {
                    final svc = Provider.of<TransferService>(context, listen: false);
                    svc.cancelTransfer(m.transferId);
                  },
                  borderRadius: BorderRadius.circular(12),
                  child: const Padding(
                    padding: EdgeInsets.all(4),
                    child: Icon(
                      Icons.close_rounded,
                      color: Colors.redAccent,
                      size: 20,
                    ),
                  ),
                ),
              ] else if (isCompleted && !isSending) ...[
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  onPressed: () => _openFile(context),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.accent.withValues(alpha: 0.2),
                    foregroundColor: AppTheme.accent,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  icon: const Icon(Icons.folder_open_rounded, size: 16),
                  label: const Text('Open', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                ),
              ],
            ],
          ),
          // "Connection lost" banner shown only when paused.
          if (isPaused) ...[
            const SizedBox(height: 6),
            Text(
              'Connection lost — will resume automatically when reconnected',
              style: TextStyle(
                color: Colors.amber.shade700,
                fontSize: 11,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: session.progress.clamp(0, 1),
              minHeight: 7,
              valueColor: AlwaysStoppedAnimation<Color>(progressColor),
              backgroundColor: progressColor.withValues(alpha: 0.15),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '${_formatBytes(session.bytesTransferred)} / ${_formatBytes(m.fileSize)}',
                style: const TextStyle(color: AppTheme.textSecondary, fontSize: 12),
              ),
              Text(
                isPaused ? 'Connection lost' : session.status.name,
                style: TextStyle(
                  color: isPaused ? Colors.amber.shade600 : AppTheme.textSecondary,
                  fontSize: 12,
                  fontWeight: isPaused ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
