import 'chunk_info.dart';

/// Default chunk size: 512 KiB. Small enough that a dropped connection
/// only loses a fraction of a second of work, large enough to keep framing
/// overhead negligible on a LAN.
const int kDefaultChunkSize = 512 * 1024;

/// Describes everything needed to receive (or resume, or swarm-share) one
/// file. This is what a sender transmits as its "OFFER" and what every
/// swarm node uses as the shared source of truth for chunk indices/hashes.
class FileManifest {
  final String transferId;
  final String fileName;
  final int fileSize;
  final int chunkSize;
  final String fileSha256;
  final List<ChunkInfo> chunks;
  final String senderId;

  const FileManifest({
    required this.transferId,
    required this.fileName,
    required this.fileSize,
    required this.chunkSize,
    required this.fileSha256,
    required this.chunks,
    required this.senderId,
  });

  int get chunkCount => chunks.length;

  Map<String, dynamic> toJson() => {
        'transferId': transferId,
        'fileName': fileName,
        'fileSize': fileSize,
        'chunkSize': chunkSize,
        'fileSha256': fileSha256,
        'senderId': senderId,
        'chunks': chunks.map((c) => c.toJson()).toList(),
      };

  factory FileManifest.fromJson(Map<String, dynamic> json) => FileManifest(
        transferId: json['transferId'] as String,
        fileName: json['fileName'] as String,
        fileSize: json['fileSize'] as int,
        chunkSize: json['chunkSize'] as int,
        fileSha256: json['fileSha256'] as String,
        senderId: json['senderId'] as String,
        chunks: (json['chunks'] as List)
            .map((c) => ChunkInfo.fromJson(c as Map<String, dynamic>))
            .toList(),
      );
}
