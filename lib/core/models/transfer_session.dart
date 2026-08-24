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
  DateTime lastUpdate;
  String? errorMessage;

  /// deviceId -> set of chunk indices known to be held by that peer.
  /// Populated via BITFIELD/HAVE gossip; this is the swarm routing table
  /// that lets nodes pull chunks from each other instead of the sender.
  final Map<String, Set<int>> peerHaveMap = {};

  /// For sending sessions: the deviceIds of the intended receivers.
  /// Used to auto-resume the transfer when a target peer comes back online
  /// after a connection drop.
  final Set<String> targetPeerIds = {};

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

  bool hasChunk(int index) => haveBitset[index] == 1;

  void markHave(int index) {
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

  double get progress =>
      manifest.fileSize == 0 ? 0 : bytesTransferred / manifest.fileSize;

  bool get isComplete => missingChunks.isEmpty;
}
