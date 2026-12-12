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

  /// Safe relative path inside a batch/folder send (POSIX `/` separators),
  /// empty for standalone file transfers.
  final String relativePath;

  /// Optional batch identifier linking files sent together in one drop/pick.
  final String? batchId;
  final int? batchCount;
  final int? batchTotalBytes;

  const FileManifest({
    required this.transferId,
    required this.fileName,
    required this.fileSize,
    required this.chunkSize,
    required this.fileSha256,
    required this.chunks,
    required this.senderId,
    this.relativePath = '',
    this.batchId,
    this.batchCount,
    this.batchTotalBytes,
  });

  int get chunkCount => chunks.length;

  /// Helper to generate sequential chunk ranges from file size and chunk size.
  static List<ChunkInfo> generateChunks({
    required int fileSize,
    required int chunkSize,
    List<String>? hashes,
  }) {
    if (fileSize <= 0 || chunkSize <= 0) return const [];
    final count = (fileSize / chunkSize).ceil();
    final result = <ChunkInfo>[];
    int offset = 0;
    for (int i = 0; i < count; i++) {
      final thisLen =
          (offset + chunkSize > fileSize) ? fileSize - offset : chunkSize;
      result.add(ChunkInfo(
        index: i,
        offset: offset,
        length: thisLen,
        sha256: (hashes != null && i < hashes.length) ? hashes[i] : '',
      ));
      offset += thisLen;
    }
    return result;
  }

  Map<String, dynamic> toJson() {
    // Only serialize explicit chunk hashes if they exist.
    // For large files (>50MB), hashes are empty anyway, so sending [] allows
    // the receiver to generate chunk offsets locally with zero wire overhead.
    final bool hasHashes =
        chunks.isNotEmpty && chunks.any((c) => c.sha256.isNotEmpty);
    return {
      'transferId': transferId,
      'fileName': fileName,
      'fileSize': fileSize,
      'chunkSize': chunkSize,
      'fileSha256': fileSha256,
      'senderId': senderId,
      'chunkCount': chunkCount,
      'chunks':
          hasHashes ? chunks.map((c) => c.toJson()).toList() : <dynamic>[],
      if (relativePath.isNotEmpty) 'relativePath': relativePath,
      if (batchId != null && batchId!.isNotEmpty) 'batchId': batchId,
      if (batchCount != null) 'batchCount': batchCount,
      if (batchTotalBytes != null) 'batchTotalBytes': batchTotalBytes,
    };
  }

  factory FileManifest.fromJson(Map<String, dynamic> json) {
    final transferId = json['transferId'] as String;
    final fileName = json['fileName'] as String;
    final fileSize = json['fileSize'] as int;
    final chunkSize = json['chunkSize'] as int;
    final fileSha256 = json['fileSha256'] as String? ?? '';
    final senderId = json['senderId'] as String;
    final relativePath = json['relativePath'] as String? ?? '';
    final batchId = json['batchId'] as String?;
    final batchCount = (json['batchCount'] as num?)?.toInt();
    final batchTotalBytes = (json['batchTotalBytes'] as num?)?.toInt();

    List<ChunkInfo> chunks;
    if (json['chunks'] != null && (json['chunks'] as List).isNotEmpty) {
      chunks = (json['chunks'] as List)
          .map((c) => ChunkInfo.fromJson(c as Map<String, dynamic>))
          .toList();
    } else {
      chunks = generateChunks(fileSize: fileSize, chunkSize: chunkSize);
    }

    return FileManifest(
      transferId: transferId,
      fileName: fileName,
      fileSize: fileSize,
      chunkSize: chunkSize,
      fileSha256: fileSha256,
      senderId: senderId,
      chunks: chunks,
      relativePath: relativePath,
      batchId: batchId,
      batchCount: batchCount,
      batchTotalBytes: batchTotalBytes,
    );
  }
}
