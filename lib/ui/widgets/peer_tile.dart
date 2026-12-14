import 'package:flutter/material.dart';

import '../../core/models/peer_info.dart';
import '../theme/app_theme.dart';

enum PeerConnectionState { idle, connecting, connected, failed }

class PeerTile extends StatelessWidget {
  final PeerInfo peer;
  final bool selected;
  final PeerConnectionState connectionState;
  final bool autoAccept;
  final bool dropHovered;
  final bool selectionMode;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const PeerTile({
    super.key,
    required this.peer,
    required this.selected,
    required this.onTap,
    this.onLongPress,
    this.connectionState = PeerConnectionState.idle,
    this.autoAccept = false,
    this.dropHovered = false,
    this.selectionMode = false,
  });

  IconData get _icon {
    switch (peer.platform) {
      case DevicePlatform.windows:
        return Icons.desktop_windows_rounded;
      case DevicePlatform.android:
        return Icons.phone_android_rounded;
      case DevicePlatform.unknown:
        return Icons.devices_other_rounded;
    }
  }

  String get _platformLabel {
    switch (peer.platform) {
      case DevicePlatform.windows:
        return 'Windows';
      case DevicePlatform.android:
        return 'Android';
      case DevicePlatform.unknown:
        return 'Nearby device';
    }
  }

  @override
  Widget build(BuildContext context) {
    final isConnected = connectionState == PeerConnectionState.connected;
    final isConnecting = connectionState == PeerConnectionState.connecting;
    final isFailed = connectionState == PeerConnectionState.failed;
    final isHighlighted = selected || isConnected || dropHovered;

    final Color borderColor = dropHovered || (isConnected && selected)
        ? AppTheme.accentLight
        : (isConnected
            ? AppTheme.success.withValues(alpha: 0.5)
            : (isConnecting
                ? AppTheme.accent.withValues(alpha: 0.6)
                : (isFailed
                    ? AppTheme.danger.withValues(alpha: 0.5)
                    : (selected
                        ? AppTheme.accent.withValues(alpha: 0.6)
                        : AppTheme.border))));

    final Color iconBoxBg = isConnected
        ? AppTheme.success.withValues(alpha: 0.12)
        : (isConnecting || selected
            ? AppTheme.accent.withValues(alpha: 0.12)
            : AppTheme.surfaceAlt);

    final Color iconColor = isConnected
        ? AppTheme.success
        : (isConnecting || selected
            ? AppTheme.accentLight
            : AppTheme.textSecondary);

    return Material(
      color: isHighlighted ? AppTheme.surfaceAlt : AppTheme.surface,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        onLongPress: onLongPress,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: borderColor,
              width: (dropHovered || (isConnected && selected)) ? 1.5 : 1.0,
            ),
          ),
          child: Row(
            children: [
              // Avatar device box
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: iconBoxBg,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(_icon, color: iconColor, size: 20),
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
                        fontSize: 14.5,
                        color: AppTheme.cardTextPrimary,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            _platformLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: AppTheme.textMuted,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        if (connectionState != PeerConnectionState.idle) ...[
                          const SizedBox(width: 6),
                          Flexible(child: _ConnectionBadge(state: connectionState)),
                        ],
                        if (autoAccept && isConnected) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: AppTheme.accent.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Text(
                              'Auto-accept',
                              style: TextStyle(
                                color: AppTheme.accentLight,
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              // Trailing state indicator
              if (isConnecting)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: AppTheme.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: AppTheme.accentLight.withValues(alpha: 0.25),
                      width: 1.0,
                    ),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 11,
                        height: 11,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.5,
                          color: AppTheme.accentLight,
                        ),
                      ),
                      SizedBox(width: 5),
                      Text(
                        'Tap to cancel',
                        style: TextStyle(
                          color: AppTheme.accentLight,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                )
              else if (isConnected && selectionMode)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: (selected
                                ? AppTheme.accent
                                : AppTheme.success)
                            .withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        selected ? 'Selected' : 'Ready',
                        style: TextStyle(
                          color: selected
                              ? AppTheme.accentLight
                              : AppTheme.success,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(
                      selected
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked_rounded,
                      color:
                          selected ? AppTheme.accentLight : AppTheme.textMuted,
                      size: 20,
                    ),
                  ],
                )
              else if (isConnected)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: AppTheme.success.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.lock_outline_rounded,
                          color: AppTheme.success, size: 12),
                      SizedBox(width: 4),
                      Text(
                        'Ready',
                        style: TextStyle(
                          color: AppTheme.success,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                )
              else if (isFailed)
                const Icon(Icons.error_outline_rounded,
                    color: AppTheme.danger, size: 18)
              else if (selected)
                const Icon(Icons.check_circle_rounded,
                    color: AppTheme.accent, size: 18)
              else
                const Icon(
                  Icons.arrow_forward_ios_rounded,
                  color: AppTheme.border,
                  size: 12,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ConnectionBadge extends StatelessWidget {
  final PeerConnectionState state;
  const _ConnectionBadge({required this.state});

  @override
  Widget build(BuildContext context) {
    switch (state) {
      case PeerConnectionState.connecting:
        return const Text(
          '· Connecting…',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: AppTheme.accentLight, fontSize: 11),
        );
      case PeerConnectionState.connected:
        return const Text(
          '· Paired',
          style: TextStyle(
            color: AppTheme.success,
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        );
      case PeerConnectionState.failed:
        return const Text(
          '· Declined',
          style: TextStyle(color: AppTheme.danger, fontSize: 11),
        );
      case PeerConnectionState.idle:
        return const SizedBox.shrink();
    }
  }
}
