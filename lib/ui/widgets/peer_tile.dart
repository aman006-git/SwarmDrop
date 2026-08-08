import 'package:flutter/material.dart';

import '../../core/models/peer_info.dart';
import '../theme/app_theme.dart';

enum PeerConnectionState { idle, connecting, connected, failed }

class PeerTile extends StatelessWidget {
  final PeerInfo peer;
  final bool selected;
  final PeerConnectionState connectionState;
  final VoidCallback onTap;

  const PeerTile({
    super.key,
    required this.peer,
    required this.selected,
    required this.onTap,
    this.connectionState = PeerConnectionState.idle,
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

  @override
  Widget build(BuildContext context) {
    final isConnected = connectionState == PeerConnectionState.connected;
    final isConnecting = connectionState == PeerConnectionState.connecting;
    final isFailed = connectionState == PeerConnectionState.failed;
    final isHighlighted = selected || isConnected || isConnecting || isFailed;

    // Border + icon color shifts when selected OR connected OR connecting.
    final accentColor = isConnected
        ? Colors.greenAccent.shade400
        : (isConnecting
            ? AppTheme.accentLight
            : (isFailed ? AppTheme.danger : AppTheme.accent));

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: isHighlighted ? AppTheme.accentDim : AppTheme.surfaceAlt,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isHighlighted ? accentColor : Colors.transparent,
            width: 1.4,
          ),
        ),
        child: Row(
          children: [
            Icon(_icon, color: isHighlighted ? accentColor : AppTheme.textSecondary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    peer.deviceName,
                    style: const TextStyle(
                        fontWeight: FontWeight.w600, fontSize: 15),
                  ),
                  Row(
                    children: [
                      Text(
                        peer.ip,
                        style: const TextStyle(
                            color: AppTheme.textSecondary, fontSize: 12),
                      ),
                      if (isHighlighted && connectionState != PeerConnectionState.idle) ...[
                        const SizedBox(width: 6),
                        _ConnectionBadge(state: connectionState),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            // Right indicator: spinner while connecting, check when connected/selected.
            if (isConnecting)
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: AppTheme.accentLight),
              )
            else if (isConnected)
              Icon(Icons.wifi_rounded,
                  color: Colors.greenAccent.shade400, size: 20)
            else if (isFailed)
              const Icon(Icons.wifi_off_rounded,
                  color: AppTheme.danger, size: 20)
            else if (selected)
              const Icon(Icons.check_circle_rounded,
                  color: AppTheme.accent, size: 20),
          ],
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
          style: TextStyle(color: AppTheme.accentLight, fontSize: 11),
        );
      case PeerConnectionState.connected:
        return Text(
          '· Connected',
          style: TextStyle(
              color: Colors.greenAccent.shade400,
              fontSize: 11,
              fontWeight: FontWeight.w600),
        );
      case PeerConnectionState.failed:
        return const Text(
          '· Connection declined',
          style: TextStyle(color: AppTheme.danger, fontSize: 11),
        );
      case PeerConnectionState.idle:
        return const SizedBox.shrink();
    }
  }
}
