import 'dart:typed_data';
import 'file_manifest.dart';

enum TransferDirection { sending, receiving }

enum TransferStatus {
  negotiating,
  transferring,
  paused,
  verifying,
  completed,
  failed,
  cancelled,
}

enum TurnSharingState {
  none,
  activeTurn,
  waitingTurn,
}

/// Live state for one file transfer. [haveBitset] is the "mathematical"
/// record of exactly which chunks are confirmed-received: bit N set means
/// chunk N's bytes are on disk and hash-verified. This is what gets
/// persisted to allow resuming from the exact missing byte range rather
/// than restarting, and what gets exchanged with swarm peers as a BITFIELD
/// message so they know what they can fetch from us / we from them.
class TransferSession {
  final FileManifest manifest;
  final TransferDirection direction;
  final String savePath;
  final Uint8List haveBitset; // 1 byte per chunk for simplicity/clarity

  TransferStatus status;
  bool userPaused;
  int bytesTransferred;
  double bytesPerSecond = 0;
  int swarmPeerCount = 0;
  TurnSharingState turnState = TurnSharingState.none;
  DateTime lastUpdate;
  DateTime? _speedSampleAt;
  int _speedSampleBytes = 0;
  String? errorMessage;

  /// deviceId -> set of chunk indices known to be held by that peer.
  /// Populated via BITFIELD/HAVE gossip; this is the swarm routing table
  /// that lets nodes pull chunks from each other instead of the sender.
  final Map<String, Set<int>> peerHaveMap = {};

  /// For sending sessions: the deviceIds of the intended receivers.
  /// Used to auto-resume the transfer when a target peer comes back online
  /// after a connection drop.
  final Set<String> targetPeerIds = {};

  /// chunkIndex -> deviceId of the swarm peer that supplied this chunk to us.
  final Map<int, String> chunkSources = {};

  /// chunkIndex -> deviceId currently serving an in-flight chunk request.
  final Map<int, String> inFlightChunkSources = {};

  /// deviceId -> verified bytes received from that peer during this session.
  final Map<String, int> bytesReceivedFromPeer = {};

  /// deviceId -> chunk bytes sent/relayed to that peer during this session.
  final Map<String, int> bytesSentToPeer = {};

  /// Known human-readable names for swarm participants (deviceId -> name).
  final Map<String, String> peerNames = {};

  /// Peer deviceIds currently holding a live TCP connection in this swarm.
  final Set<String> connectedSwarmPeerIds = {};

  TransferSession({
    required this.manifest,
    required this.direction,
    required this.savePath,
    Uint8List? haveBitset,
    this.status = TransferStatus.negotiating,
    this.userPaused = false,
    this.bytesTransferred = 0,
  })  : haveBitset = haveBitset ?? Uint8List(manifest.chunkCount),
        lastUpdate = DateTime.now();

  /// Bytes received directly from the original file sender.
  int get bytesFromOriginalSender =>
      manifest.senderId.isEmpty ? 0 : (bytesReceivedFromPeer[manifest.senderId] ?? 0);

  /// Bytes received via P2P relay from fellow receivers instead of the sender.
  int get bytesFromRelayPeers {
    int total = 0;
    for (final entry in bytesReceivedFromPeer.entries) {
      if (entry.key != manifest.senderId) {
        total += entry.value;
      }
    }
    return total;
  }

  /// Total received bytes attributed to a known source peer in this session.
  int get totalAttributedReceivedBytes =>
      bytesFromOriginalSender + bytesFromRelayPeers;

  /// Fraction (0.0–1.0) of attributed received bytes pulled from fellow swarm peers.
  double get p2pOffloadRatio {
    final total = totalAttributedReceivedBytes;
    if (total <= 0) return 0.0;
    return (bytesFromRelayPeers / total).clamp(0.0, 1.0);
  }

  /// Total chunk bytes uploaded or relayed out to peers in this session.
  int get totalBytesSentToPeers {
    int total = 0;
    for (final bytes in bytesSentToPeer.values) {
      total += bytes;
    }
    return total;
  }

  void recordChunkReceivedFrom(int chunkIndex, String sourceDeviceId, int bytes) {
    if (sourceDeviceId.isEmpty) return;
    chunkSources[chunkIndex] = sourceDeviceId;
    bytesReceivedFromPeer[sourceDeviceId] =
        (bytesReceivedFromPeer[sourceDeviceId] ?? 0) + bytes;
  }

  void recordChunkSentTo(String targetDeviceId, int bytes) {
    if (targetDeviceId.isEmpty) return;
    bytesSentToPeer[targetDeviceId] =
        (bytesSentToPeer[targetDeviceId] ?? 0) + bytes;
  }

  bool hasChunk(int index) =>
      index >= 0 && index < haveBitset.length && haveBitset[index] == 1;

  void markHave(int index) {
    if (index < 0 || index >= haveBitset.length) return;
    haveBitset[index] = 1;
    recalculateBytesTransferred();
    lastUpdate = DateTime.now();
  }

  int get completedChunkCount {
    int count = 0;
    for (int i = 0; i < haveBitset.length; i++) {
      if (haveBitset[i] == 1) count++;
    }
    return count;
  }

  void recalculateBytesTransferred() {
    int bytes = 0;
    for (int i = 0; i < haveBitset.length && i < manifest.chunks.length; i++) {
      if (haveBitset[i] == 1) {
        bytes += manifest.chunks[i].length;
      }
    }
    bytesTransferred = bytes;
  }

  List<int> get missingChunks => [
        for (int i = 0; i < haveBitset.length; i++)
          if (haveBitset[i] == 0) i
      ];

  List<int> get haveIndices => [
        for (int i = 0; i < haveBitset.length; i++)
          if (haveBitset[i] == 1) i
      ];

  double get progress => manifest.fileSize == 0
      ? (status == TransferStatus.completed ? 1.0 : 0.0)
      : bytesTransferred / manifest.fileSize;

  bool get isComplete => missingChunks.isEmpty;

  Duration? get eta {
    if (status != TransferStatus.transferring || bytesPerSecond < 1024) {
      return null;
    }
    final remaining = manifest.fileSize - bytesTransferred;
    if (remaining <= 0) return Duration.zero;
    return Duration(seconds: (remaining / bytesPerSecond).ceil());
  }

  void updateSpeedSample([DateTime? now]) {
    final ts = now ?? DateTime.now();
    if (_speedSampleAt == null) {
      _speedSampleAt = ts;
      _speedSampleBytes = bytesTransferred;
      return;
    }
    final elapsedMs = ts.difference(_speedSampleAt!).inMilliseconds;
    if (elapsedMs < 250) return;

    final deltaBytes = bytesTransferred - _speedSampleBytes;
    if (deltaBytes > 0) {
      final instantRate = deltaBytes / (elapsedMs / 1000.0);
      bytesPerSecond = bytesPerSecond <= 0
          ? instantRate
          : (0.35 * instantRate) + (0.65 * bytesPerSecond);
    } else if (elapsedMs >= 1500) {
      bytesPerSecond *= 0.5;
      if (bytesPerSecond < 512) bytesPerSecond = 0;
    }
    _speedSampleAt = ts;
    _speedSampleBytes = bytesTransferred;
  }

  void resetMetrics() {
    bytesPerSecond = 0;
    turnState = TurnSharingState.none;
    _speedSampleAt = null;
    _speedSampleBytes = bytesTransferred;
  }
}
