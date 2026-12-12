import 'dart:math';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/models/peer_info.dart';
import '../../core/models/transfer_session.dart';
import '../../services/transfer_service.dart';
import '../theme/app_theme.dart';
import 'peer_tile.dart';

/// Signature palette for distinguishing swarm contributors in both the
/// Mesh Graph and the Chunk Map legend.
const List<Color> _kRelayPeerColors = [
  Color(0xFF10B981), // Emerald
  Color(0xFFA855F7), // Violet
  Color(0xFF06B6D4), // Cyan
  Color(0xFFEC4899), // Pink
  Color(0xFFF97316), // Orange
  Color(0xFF84CC16), // Lime
];

const int _kMaxDisplayCells = 320;

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  final i = (log(bytes) / log(1024)).floor().clamp(0, units.length - 1);
  final val = bytes / pow(1024, i);
  return '${val.toStringAsFixed(val < 10 && i > 0 ? 1 : 0)} ${units[i]}';
}

class SwarmNodeSummary {
  final String deviceId;
  final String displayName;
  final DevicePlatform platform;
  final bool isLocal;
  final bool isSeed;
  final bool isConnected;
  final Color color;
  final int haveChunks;
  final int totalChunks;
  final int bytesSentToLocal;
  final int bytesSentByLocal;
  final int activeInFlightCount;

  const SwarmNodeSummary({
    required this.deviceId,
    required this.displayName,
    required this.platform,
    required this.isLocal,
    required this.isSeed,
    required this.isConnected,
    required this.color,
    required this.haveChunks,
    required this.totalChunks,
    required this.bytesSentToLocal,
    required this.bytesSentByLocal,
    required this.activeInFlightCount,
  });

  double get progress =>
      totalChunks <= 0 ? 1.0 : (haveChunks / totalChunks).clamp(0.0, 1.0);
}

class SwarmEdgeSummary {
  final String fromId;
  final String toId;
  final Color color;
  final int bytesTransferred;
  final bool isActive;

  const SwarmEdgeSummary({
    required this.fromId,
    required this.toId,
    required this.color,
    required this.bytesTransferred,
    required this.isActive,
  });
}

class SwarmSnapshot {
  final List<SwarmNodeSummary> nodes;
  final List<SwarmEdgeSummary> edges;
  final Map<String, Color> peerColors;
  final Map<String, int> chunkCountBySource;
  final String localId;
  final String seedId;

  const SwarmSnapshot({
    required this.nodes,
    required this.edges,
    required this.peerColors,
    required this.chunkCountBySource,
    required this.localId,
    required this.seedId,
  });

  /// Builds a normalized view of all known swarm nodes, colors, and active
  /// peer-to-peer links from [session].
  factory SwarmSnapshot.fromSession(
    TransferSession session,
    TransferService svc,
  ) {
    final totalChunks = session.manifest.chunkCount;
    final seedId = session.manifest.senderId;
    final svcId = svc.localDeviceIdOrEmpty;
    final localId = svcId.isNotEmpty
        ? svcId
        : (session.direction == TransferDirection.sending
            ? (seedId.isNotEmpty ? seedId : 'local-sender')
            : 'local-receiver');

    final peerMap = {for (final p in svc.peers) p.deviceId: p};
    final orderedIds = <String>[];
    void addId(String id) {
      if (id.isNotEmpty && !orderedIds.contains(id)) {
        orderedIds.add(id);
      }
    }

    if (seedId.isNotEmpty) addId(seedId);
    addId(localId);
    for (final id in session.targetPeerIds) {
      addId(id);
    }
    for (final id in session.connectedSwarmPeerIds) {
      addId(id);
    }
    for (final id in session.peerHaveMap.keys) {
      addId(id);
    }
    for (final id in session.bytesReceivedFromPeer.keys) {
      addId(id);
    }
    for (final id in session.bytesSentToPeer.keys) {
      addId(id);
    }
    for (final id in session.inFlightChunkSources.values) {
      addId(id);
    }
    for (final id in session.chunkSources.values) {
      addId(id);
    }

    // Assign stable colors: seed gets electric blue; fellow peers get relay hues.
    final peerColors = <String, Color>{};
    int relayPaletteIdx = 0;
    for (final id in orderedIds) {
      if (id == seedId) {
        peerColors[id] = AppTheme.accent;
      } else if (id == localId &&
          session.direction == TransferDirection.receiving) {
        peerColors[id] = AppTheme.accentLight;
      } else {
        peerColors[id] =
            _kRelayPeerColors[relayPaletteIdx % _kRelayPeerColors.length];
        relayPaletteIdx++;
      }
    }

    final chunkCountBySource = <String, int>{};
    for (final srcId in session.chunkSources.values) {
      chunkCountBySource[srcId] = (chunkCountBySource[srcId] ?? 0) + 1;
    }

    final inFlightPerSource = <String, int>{};
    for (final srcId in session.inFlightChunkSources.values) {
      inFlightPerSource[srcId] = (inFlightPerSource[srcId] ?? 0) + 1;
    }

    final nodes = <SwarmNodeSummary>[];
    for (final id in orderedIds) {
      final isLocal = id == localId;
      final isSeed = id == seedId;
      final peer = peerMap[id];
      final platform = isLocal
          ? (svc.isReady ? svc.platform : DevicePlatform.unknown)
          : (peer?.platform ?? DevicePlatform.unknown);
      final rawName = isLocal
          ? svc.localDeviceNameOrDefault
          : svc.resolvePeerName(id, session);

      final haveChunks = isLocal
          ? session.completedChunkCount
          : (isSeed && session.direction == TransferDirection.receiving
              ? totalChunks
              : (session.peerHaveMap[id]?.length ?? 0));

      final isConnected = isLocal
          ? session.status == TransferStatus.transferring
          : (session.connectedSwarmPeerIds.contains(id) ||
              svc.peerConnectionStatus[id] == PeerConnectionState.connected);

      nodes.add(SwarmNodeSummary(
        deviceId: id,
        displayName: rawName,
        platform: platform,
        isLocal: isLocal,
        isSeed: isSeed,
        isConnected: isConnected,
        color: peerColors[id] ?? AppTheme.accentLight,
        haveChunks: haveChunks.clamp(0, totalChunks),
        totalChunks: totalChunks,
        bytesSentToLocal: session.bytesReceivedFromPeer[id] ?? 0,
        bytesSentByLocal: session.bytesSentToPeer[id] ?? 0,
        activeInFlightCount: inFlightPerSource[id] ?? 0,
      ));
    }

    final edges = <SwarmEdgeSummary>[];
    final isTransferring = session.status == TransferStatus.transferring;
    for (final node in nodes) {
      if (node.isLocal) continue;
      final recvBytes = node.bytesSentToLocal;
      final sentBytes = node.bytesSentByLocal;
      final pullingFromNode =
          node.activeInFlightCount > 0 || recvBytes > 0 || (node.isSeed && isTransferring && session.direction == TransferDirection.receiving);
      final pushingToNode =
          sentBytes > 0 || (session.direction == TransferDirection.sending && isTransferring && node.isConnected);

      if (pullingFromNode) {
        edges.add(SwarmEdgeSummary(
          fromId: node.deviceId,
          toId: localId,
          color: node.color,
          bytesTransferred: recvBytes,
          isActive: isTransferring &&
              (node.activeInFlightCount > 0 || node.isConnected),
        ));
      }
      if (pushingToNode) {
        edges.add(SwarmEdgeSummary(
          fromId: localId,
          toId: node.deviceId,
          color: peerColors[localId] ?? AppTheme.accent,
          bytesTransferred: sentBytes,
          isActive: isTransferring && node.isConnected,
        ));
      }
      if (!pullingFromNode && !pushingToNode) {
        edges.add(SwarmEdgeSummary(
          fromId: seedId.isNotEmpty ? seedId : localId,
          toId: node.deviceId,
          color: node.color,
          bytesTransferred: 0,
          isActive: false,
        ));
      }
    }

    return SwarmSnapshot(
      nodes: nodes,
      edges: edges,
      peerColors: peerColors,
      chunkCountBySource: chunkCountBySource,
      localId: localId,
      seedId: seedId,
    );
  }
}

/// Interactive modal dashboard visualizing the live peer mesh and chunk
/// verification map (`haveBitset`) for one transfer session.
class SwarmVisualizerSheet extends StatefulWidget {
  final String transferId;

  const SwarmVisualizerSheet({
    super.key,
    required this.transferId,
  });

  static Future<void> show(
    BuildContext context, {
    required String transferId,
  }) {
    final screenWidth = MediaQuery.of(context).size.width;
    if (screenWidth >= 680) {
      return showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
          backgroundColor: AppTheme.surface,
          insetPadding:
              const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: const BorderSide(color: AppTheme.border),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600, maxHeight: 720),
            child: SwarmVisualizerSheet(transferId: transferId),
          ),
        ),
      );
    }
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.84,
        minChildSize: 0.52,
        maxChildSize: 0.94,
        builder: (_, __) => SwarmVisualizerSheet(transferId: transferId),
      ),
    );
  }

  @override
  State<SwarmVisualizerSheet> createState() => _SwarmVisualizerSheetState();
}

class _SwarmVisualizerSheetState extends State<SwarmVisualizerSheet>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulseController;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1800),
    );
  }

  @override
  void dispose() {
    _pulseController.dispose();
    super.dispose();
  }

  void _syncAnimation(bool active) {
    if (active && !_pulseController.isAnimating) {
      _pulseController.repeat();
    } else if (!active && _pulseController.isAnimating) {
      _pulseController.stop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final svc = Provider.of<TransferService>(context, listen: false);
    return ValueListenableBuilder<List<TransferSession>>(
      valueListenable: svc.sessionNotifier,
      builder: (context, allSessions, _) {
        final session = allSessions
                .where((s) => s.manifest.transferId == widget.transferId)
                .firstOrNull ??
            svc.sessions[widget.transferId];

        if (session == null) {
          _syncAnimation(false);
          return Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.hub_outlined,
                    size: 36, color: AppTheme.textMuted),
                const SizedBox(height: 12),
                const Text(
                  'Transfer session ended',
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 14),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Close'),
                ),
              ],
            ),
          );
        }

        final isTransferring = session.status == TransferStatus.transferring;
        _syncAnimation(isTransferring);

        final snapshot = SwarmSnapshot.fromSession(session, svc);
        final m = session.manifest;
        final isSending = session.direction == TransferDirection.sending;
        final activePeerLinks =
            snapshot.edges.where((e) => e.isActive).length;
        final offloadPct = (session.p2pOffloadRatio * 100).round();

        final secondMetricLabel = isSending
            ? 'TOTAL UPLOADED'
            : (session.bytesFromRelayPeers > 0
                ? 'P2P OFFLOAD'
                : (session.totalBytesSentToPeers > 0
                    ? 'P2P RELAYED'
                    : 'DIRECT LINK'));
        final secondMetricValue = isSending
            ? _formatBytes(session.totalBytesSentToPeers > 0
                ? session.totalBytesSentToPeers
                : session.bytesTransferred)
            : (session.bytesFromRelayPeers > 0
                ? '$offloadPct%'
                : (session.totalBytesSentToPeers > 0
                    ? '↑ ${_formatBytes(session.totalBytesSentToPeers)}'
                    : 'Direct'));
        final secondMetricSub = isSending
            ? '${snapshot.nodes.where((n) => !n.isLocal).length} receiver(s)'
            : (session.bytesFromRelayPeers > 0
                ? '${_formatBytes(session.bytesFromRelayPeers)} from peers'
                : (session.totalBytesSentToPeers > 0
                    ? 'shared to swarm'
                    : '${_formatBytes(session.bytesTransferred)} from seed'));

        return SafeArea(
          child: Column(
            children: [
              // Drag handle + Header
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 10, 12, 10),
                child: Column(
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: AppTheme.border,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    Row(
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: AppTheme.accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: const Icon(
                            Icons.hub_rounded,
                            color: AppTheme.accentLight,
                            size: 18,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Text(
                                    'Live Swarm Visualizer',
                                    style: TextStyle(
                                      color: AppTheme.textPrimary,
                                      fontSize: 15.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  _StatusChip(status: session.status),
                                ],
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${m.fileName} · ${_formatBytes(m.fileSize)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: AppTheme.textSecondary,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: 'Close',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(
                            Icons.close_rounded,
                            color: AppTheme.textSecondary,
                            size: 20,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const Divider(),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // KPI Strip
                      Row(
                        children: [
                          Expanded(
                            child: _KpiCard(
                              label: 'SWARM NODES',
                              value: '${snapshot.nodes.length}',
                              sub: activePeerLinks > 0
                                  ? '$activePeerLinks active link${activePeerLinks == 1 ? '' : 's'}'
                                  : _speedText(session),
                              accentColor: AppTheme.accentLight,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _KpiCard(
                              label: secondMetricLabel,
                              value: secondMetricValue,
                              sub: secondMetricSub,
                              accentColor: AppTheme.success,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _KpiCard(
                              label: 'CHUNKS',
                              value:
                                  '${session.completedChunkCount}/${m.chunkCount}',
                              sub: session.inFlightChunkSources.isNotEmpty
                                  ? '${session.inFlightChunkSources.length} in flight'
                                  : '${(session.progress * 100).round()}% done',
                              accentColor: session.inFlightChunkSources.isNotEmpty
                                  ? AppTheme.warning
                                  : AppTheme.accent,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),

                      // Mesh Graph
                      _SectionContainer(
                        title: 'PEER MESH TOPOLOGY',
                        trailing: activePeerLinks > 0
                            ? 'Live flow'
                            : (session.status == TransferStatus.completed
                                ? 'Finished'
                                : 'Standby'),
                        child: SizedBox(
                          height: 200,
                          child: AnimatedBuilder(
                            animation: _pulseController,
                            builder: (context, _) {
                              return CustomPaint(
                                size: Size.infinite,
                                painter: _SwarmMeshPainter(
                                  snapshot: snapshot,
                                  pulse: _pulseController.value,
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),

                      // Chunk Matrix Map
                      _SectionContainer(
                        title: 'CHUNK MAP (HAVEBITSET)',
                        trailing: _chunkGranularityLabel(session),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _ChunkMapGrid(
                              session: session,
                              snapshot: snapshot,
                              pulseAnimation: _pulseController,
                            ),
                            const SizedBox(height: 10),
                            _ChunkLegend(
                              session: session,
                              snapshot: snapshot,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),

                      // Peer Breakdown
                      _SectionContainer(
                        title: 'SWARM PARTICIPANTS',
                        trailing: '${snapshot.nodes.length} total',
                        child: Column(
                          children: snapshot.nodes
                              .map((n) => _PeerBreakdownRow(
                                    node: n,
                                    isLast: n == snapshot.nodes.last,
                                  ))
                              .toList(),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  String _speedText(TransferSession session) {
    if (session.status == TransferStatus.transferring &&
        session.bytesPerSecond >= 1024) {
      return '${_formatBytes(session.bytesPerSecond.round())}/s';
    }
    return session.status.name;
  }

  String _chunkGranularityLabel(TransferSession session) {
    final total = session.manifest.chunkCount;
    if (total <= 0) return '0 chunks';
    final chunkSizeText = _formatBytes(session.manifest.chunkSize);
    if (total <= _kMaxDisplayCells) {
      return '1 cell = 1 chunk ($chunkSizeText)';
    }
    final perCell = (total / _kMaxDisplayCells).ceil();
    return '1 cell = $perCell chunks';
  }
}

class _StatusChip extends StatelessWidget {
  final TransferStatus status;
  const _StatusChip({required this.status});

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (status) {
      TransferStatus.negotiating => ('Connecting', AppTheme.accentLight),
      TransferStatus.transferring => ('Live', AppTheme.accent),
      TransferStatus.paused => ('Paused', AppTheme.warning),
      TransferStatus.verifying => ('Verifying', AppTheme.accentLight),
      TransferStatus.completed => ('Completed', AppTheme.success),
      TransferStatus.failed => ('Failed', AppTheme.danger),
      TransferStatus.cancelled => ('Cancelled', AppTheme.textMuted),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _KpiCard extends StatelessWidget {
  final String label;
  final String value;
  final String sub;
  final Color accentColor;

  const _KpiCard({
    required this.label,
    required this.value,
    required this.sub,
    required this.accentColor,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      decoration: BoxDecoration(
        color: AppTheme.bg.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: AppTheme.textMuted,
              fontSize: 9.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: accentColor,
              fontSize: 16,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 2),
          Text(
            sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: AppTheme.textSecondary,
              fontSize: 10.5,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionContainer extends StatelessWidget {
  final String title;
  final String trailing;
  final Widget child;

  const _SectionContainer({
    required this.title,
    required this.trailing,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppTheme.bg.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    color: AppTheme.textMuted,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.6,
                  ),
                ),
              ),
              Text(
                trailing,
                style: const TextStyle(
                  color: AppTheme.textSecondary,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }
}

class _SwarmMeshPainter extends CustomPainter {
  final SwarmSnapshot snapshot;
  final double pulse;

  _SwarmMeshPainter({
    required this.snapshot,
    required this.pulse,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final nodes = snapshot.nodes;
    if (nodes.isEmpty || size.width <= 0 || size.height <= 0) return;

    final positions = _computePositions(nodes, size);

    // Draw edges first so nodes render cleanly on top.
    for (final edge in snapshot.edges) {
      final p1 = positions[edge.fromId];
      final p2 = positions[edge.toId];
      if (p1 == null || p2 == null) continue;

      final linePaint = Paint()
        ..color = edge.isActive
            ? edge.color.withValues(alpha: 0.72)
            : AppTheme.border.withValues(alpha: 0.8)
        ..strokeWidth = edge.isActive ? 2.4 : 1.3
        ..style = PaintingStyle.stroke;

      canvas.drawLine(p1, p2, linePaint);

      if (edge.isActive) {
        // Two staggered animated packet dots traveling from source -> target.
        for (int k = 0; k < 2; k++) {
          final t = (pulse + k * 0.5) % 1.0;
          final dotPos = Offset.lerp(p1, p2, t)!;
          final glowPaint = Paint()
            ..color = edge.color.withValues(alpha: 0.32)
            ..style = PaintingStyle.fill;
          final dotPaint = Paint()
            ..color = Colors.white
            ..style = PaintingStyle.fill;
          canvas.drawCircle(dotPos, 5.5, glowPaint);
          canvas.drawCircle(dotPos, 2.6, dotPaint);
        }
      }

      if (edge.bytesTransferred > 0) {
        final mid = Offset.lerp(p1, p2, 0.5)!;
        _drawBadgeText(
          canvas,
          _formatBytes(edge.bytesTransferred),
          mid,
          edge.color,
        );
      }
    }

    // Draw nodes
    for (final node in nodes) {
      final center = positions[node.deviceId]!;
      const radius = 21.0;

      if (node.isConnected) {
        final ringPaint = Paint()
          ..color = node.color.withValues(
              alpha: 0.14 + 0.12 * sin(pulse * pi * 2))
          ..style = PaintingStyle.fill;
        canvas.drawCircle(center, radius + 7, ringPaint);
      }

      final fillPaint = Paint()
        ..color = AppTheme.surface
        ..style = PaintingStyle.fill;
      canvas.drawCircle(center, radius, fillPaint);

      final borderPaint = Paint()
        ..color = node.isConnected
            ? node.color
            : AppTheme.textMuted.withValues(alpha: 0.45)
        ..strokeWidth = node.isLocal ? 2.5 : 2.0
        ..style = PaintingStyle.stroke;
      canvas.drawCircle(center, radius, borderPaint);

      // Subtle completion arc around node
      if (node.totalChunks > 0) {
        final arcPaint = Paint()
          ..color = node.color.withValues(alpha: 0.9)
          ..strokeWidth = 3.0
          ..strokeCap = StrokeCap.round
          ..style = PaintingStyle.stroke;
        canvas.drawArc(
          Rect.fromCircle(center: center, radius: radius - 4),
          -pi / 2,
          2 * pi * node.progress,
          false,
          arcPaint,
        );
      }

      // Inner percentage or role glyph
      final centerLabel = node.isSeed
          ? 'SEED'
          : '${(node.progress * 100).round()}%';
      final tpCenter = TextPainter(
        text: TextSpan(
          text: centerLabel,
          style: TextStyle(
            color: AppTheme.textPrimary,
            fontSize: node.isSeed ? 8.5 : 9.5,
            fontWeight: FontWeight.w700,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tpCenter.paint(
        canvas,
        center - Offset(tpCenter.width / 2, tpCenter.height / 2),
      );

      // Name label underneath node
      final caption = node.isLocal ? '${node.displayName} (You)' : node.displayName;
      final trimmed =
          caption.length > 16 ? '${caption.substring(0, 14)}…' : caption;
      final tpLabel = TextPainter(
        text: TextSpan(
          text: trimmed,
          style: TextStyle(
            color: node.isLocal ? AppTheme.textPrimary : AppTheme.textSecondary,
            fontSize: 10.5,
            fontWeight: node.isLocal ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tpLabel.paint(
        canvas,
        Offset(
          (center.dx - tpLabel.width / 2).clamp(2.0, max(2.0, size.width - tpLabel.width - 2)),
          center.dy + radius + 6,
        ),
      );
    }
  }

  Map<String, Offset> _computePositions(List<SwarmNodeSummary> nodes, Size size) {
    final map = <String, Offset>{};
    if (nodes.length == 1) {
      map[nodes.first.deviceId] = Offset(size.width / 2, size.height / 2 - 8);
      return map;
    }
    if (nodes.length == 2) {
      final left = nodes.firstWhere((n) => n.isSeed, orElse: () => nodes[0]);
      final right = nodes.firstWhere((n) => n.deviceId != left.deviceId);
      map[left.deviceId] = Offset(size.width * 0.24, size.height * 0.45);
      map[right.deviceId] = Offset(size.width * 0.76, size.height * 0.45);
      return map;
    }

    // Place seed at top-center, and spread remaining peers on an arc below.
    final seed = nodes.firstWhere((n) => n.isSeed, orElse: () => nodes.first);
    map[seed.deviceId] = Offset(size.width / 2, 34);
    final others = nodes.where((n) => n.deviceId != seed.deviceId).toList();
    final spanX = size.width - 96;
    const startX = 48.0;
    for (int i = 0; i < others.length; i++) {
      final frac = others.length == 1 ? 0.5 : i / (others.length - 1);
      final x = startX + spanX * frac;
      // Slight gentle U-curve so center peers sit slightly lower cleanly.
      final curve = sin(frac * pi) * 18.0;
      final y = size.height - 56 + (1 - curve / 18.0) * -10;
      map[others[i].deviceId] = Offset(x, y);
    }
    return map;
  }

  void _drawBadgeText(Canvas canvas, String text, Offset center, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: const TextStyle(
          color: AppTheme.textPrimary,
          fontSize: 9,
          fontWeight: FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final rect = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: center,
        width: tp.width + 10,
        height: tp.height + 5,
      ),
      const Radius.circular(6),
    );
    canvas.drawRRect(rect, Paint()..color = AppTheme.surfaceAlt);
    canvas.drawRRect(
      rect,
      Paint()
        ..color = color.withValues(alpha: 0.65)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    tp.paint(canvas, center - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(covariant _SwarmMeshPainter oldDelegate) {
    return oldDelegate.pulse != pulse || oldDelegate.snapshot != snapshot;
  }
}

class _ChunkMapGrid extends StatelessWidget {
  final TransferSession session;
  final SwarmSnapshot snapshot;
  final Animation<double> pulseAnimation;

  const _ChunkMapGrid({
    required this.session,
    required this.snapshot,
    required this.pulseAnimation,
  });

  @override
  Widget build(BuildContext context) {
    final total = session.manifest.chunkCount;
    if (total <= 0) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Center(
          child: Text(
            'Empty file (0 chunks)',
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final buckets = total <= _kMaxDisplayCells ? total : _kMaxDisplayCells;
        const targetCellExtent = 12.0;
        const spacing = 3.0;
        final cols = max(10, ((width + spacing) / (targetCellExtent + spacing)).floor());
        final rows = (buckets / cols).ceil();
        final cellSize = (width - (cols - 1) * spacing) / cols;
        final clampedCell = cellSize.clamp(6.0, 16.0);
        final height = rows * clampedCell + max(0, rows - 1) * spacing;

        return AnimatedBuilder(
          animation: pulseAnimation,
          builder: (context, _) {
            return SizedBox(
              width: width,
              height: height,
              child: CustomPaint(
                painter: _ChunkMapPainter(
                  session: session,
                  snapshot: snapshot,
                  cols: cols,
                  buckets: buckets,
                  cellSize: clampedCell,
                  spacing: spacing,
                  pulse: pulseAnimation.value,
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class _ChunkMapPainter extends CustomPainter {
  final TransferSession session;
  final SwarmSnapshot snapshot;
  final int cols;
  final int buckets;
  final double cellSize;
  final double spacing;
  final double pulse;

  _ChunkMapPainter({
    required this.session,
    required this.snapshot,
    required this.cols,
    required this.buckets,
    required this.cellSize,
    required this.spacing,
    required this.pulse,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final total = session.manifest.chunkCount;
    if (total <= 0 || buckets <= 0) return;

    final chunksPerCell = (total / buckets).ceil();
    final defaultCompleteColor = session.direction == TransferDirection.sending
        ? AppTheme.accent
        : AppTheme.accentLight;

    for (int cell = 0; cell < buckets; cell++) {
      final start = cell * chunksPerCell;
      if (start >= total) break;
      final end = min(total, start + chunksPerCell);
      final count = end - start;

      int doneCount = 0;
      bool hasInFlight = false;
      final sourceTally = <String, int>{};

      for (int idx = start; idx < end; idx++) {
        if (session.hasChunk(idx)) {
          doneCount++;
          final src = session.chunkSources[idx];
          if (src != null && src.isNotEmpty) {
            sourceTally[src] = (sourceTally[src] ?? 0) + 1;
          }
        } else if (session.inFlightChunkSources.containsKey(idx)) {
          hasInFlight = true;
        }
      }

      Color? dominantColor;
      if (sourceTally.isNotEmpty) {
        String bestId = '';
        int bestCount = -1;
        for (final entry in sourceTally.entries) {
          if (entry.value > bestCount) {
            bestCount = entry.value;
            bestId = entry.key;
          }
        }
        dominantColor = snapshot.peerColors[bestId];
      }

      final row = cell ~/ cols;
      final col = cell % cols;
      final left = col * (cellSize + spacing);
      final top = row * (cellSize + spacing);
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(left, top, cellSize, cellSize),
        const Radius.circular(2.5),
      );

      final Color fillColor;
      if (doneCount == count) {
        fillColor = dominantColor ?? defaultCompleteColor;
      } else if (doneCount > 0) {
        final base = dominantColor ?? defaultCompleteColor;
        final ratio = (doneCount / count).clamp(0.25, 0.9);
        fillColor = Color.lerp(AppTheme.surfaceAlt, base, ratio)!;
      } else if (hasInFlight) {
        final alpha = 0.45 + 0.45 * sin(pulse * pi * 2).abs();
        fillColor = AppTheme.warning.withValues(alpha: alpha);
      } else {
        fillColor = AppTheme.surfaceAlt;
      }

      canvas.drawRRect(rect, Paint()..color = fillColor);

      if (hasInFlight && doneCount < count) {
        canvas.drawRRect(
          rect,
          Paint()
            ..color = AppTheme.warning
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.0,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _ChunkMapPainter oldDelegate) => true;
}

class _ChunkLegend extends StatelessWidget {
  final TransferSession session;
  final SwarmSnapshot snapshot;

  const _ChunkLegend({
    required this.session,
    required this.snapshot,
  });

  @override
  Widget build(BuildContext context) {
    final items = <Widget>[];
    final isReceiving = session.direction == TransferDirection.receiving;

    if (isReceiving && snapshot.chunkCountBySource.isNotEmpty) {
      for (final node in snapshot.nodes) {
        if (node.isLocal) continue;
        final chunks = snapshot.chunkCountBySource[node.deviceId] ?? 0;
        if (chunks <= 0) continue;
        items.add(_LegendItem(
          color: node.color,
          label: '${node.displayName} ($chunks)',
        ));
      }
    }

    final unattributedDone =
        session.completedChunkCount - session.chunkSources.length;
    if (unattributedDone > 0) {
      items.add(_LegendItem(
        color: isReceiving ? AppTheme.accentLight : AppTheme.accent,
        label: isReceiving
            ? 'Verified ($unattributedDone)'
            : 'Ready / Seeded ($unattributedDone)',
      ));
    }

    if (session.inFlightChunkSources.isNotEmpty) {
      items.add(_LegendItem(
        color: AppTheme.warning,
        label: 'In-flight (${session.inFlightChunkSources.length})',
      ));
    }

    final remaining = session.manifest.chunkCount - session.completedChunkCount;
    if (remaining > 0) {
      items.add(_LegendItem(
        color: AppTheme.surfaceAlt,
        borderColor: AppTheme.border,
        label: 'Pending ($remaining)',
      ));
    }

    if (items.isEmpty) return const SizedBox.shrink();

    return Wrap(
      spacing: 12,
      runSpacing: 6,
      children: items,
    );
  }
}

class _LegendItem extends StatelessWidget {
  final Color color;
  final Color? borderColor;
  final String label;

  const _LegendItem({
    required this.color,
    this.borderColor,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(2.5),
            border:
                borderColor != null ? Border.all(color: borderColor!) : null,
          ),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: const TextStyle(
            color: AppTheme.textSecondary,
            fontSize: 11,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

class _PeerBreakdownRow extends StatelessWidget {
  final SwarmNodeSummary node;
  final bool isLast;

  const _PeerBreakdownRow({
    required this.node,
    required this.isLast,
  });

  @override
  Widget build(BuildContext context) {
    final pct = (node.progress * 100).round();
    final statParts = <String>[
      '${node.haveChunks}/${node.totalChunks} chunks ($pct%)',
      if (node.bytesSentToLocal > 0)
        '↓ ${_formatBytes(node.bytesSentToLocal)}',
      if (node.bytesSentByLocal > 0)
        '↑ ${_formatBytes(node.bytesSentByLocal)}',
    ];

    return Padding(
      padding: EdgeInsets.only(bottom: isLast ? 0 : 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  color: node.color,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        node.isLocal
                            ? '${node.displayName} (You)'
                            : node.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (node.isSeed) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: AppTheme.accent.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          'SEED',
                          style: TextStyle(
                            color: AppTheme.accentLight,
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                statParts.join(' · '),
                style: const TextStyle(
                  color: AppTheme.textSecondary,
                  fontSize: 11,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: node.progress,
              minHeight: 4,
              valueColor: AlwaysStoppedAnimation<Color>(node.color),
              backgroundColor: AppTheme.surfaceAlt,
            ),
          ),
        ],
      ),
    );
  }
}
