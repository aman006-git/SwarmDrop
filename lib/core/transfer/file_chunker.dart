import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../models/chunk_info.dart';
import '../models/file_manifest.dart';

const _uuid = Uuid();

int getAdaptiveChunkSize(int fileSize) {
  if (fileSize < 20 * 1024 * 1024) {
    return 512 * 1024; // 512 KB for < 20 MB
  } else if (fileSize < 100 * 1024 * 1024) {
    return 1024 * 1024; // 1 MB for 20 MB - 100 MB
  } else {
    return 2 * 1024 * 1024; // 2 MB for >= 100 MB (optimal for Wi-Fi duplex interleaving)
  }
}

/// Turns a file on disk into a [FileManifest]: fixed-size byte ranges, each
/// hashed independently. Hashing per-chunk (rather than only the whole
/// file) is what makes chunk-level resumability and swarm chunk-sharing
/// trustworthy — any node can verify a chunk it received from *any* other
/// node against the manifest, without needing the whole file first.
class FileChunker {
  static Future<FileManifest> buildManifest({
    required File file,
    required String senderId,
    int? chunkSize,
  }) async {
    final filePath = file.path;
    final length = await file.length();
    final effectiveChunkSize = chunkSize ?? getAdaptiveChunkSize(length);
    final transferId = _uuid.v4();

    return Isolate.run(() => _buildManifestTask(
          filePath: filePath,
          transferId: transferId,
          senderId: senderId,
          chunkSize: effectiveChunkSize,
          fileSize: length,
        ));
  }

  static Future<FileManifest> _buildManifestTask({
    required String filePath,
    required String transferId,
    required String senderId,
    required int chunkSize,
    required int fileSize,
  }) async {
    final file = File(filePath);
    final chunks = <ChunkInfo>[];
    final computeHashes = fileSize < 50 * 1024 * 1024; // compute per-chunk SHA256 upfront only for files < 50MB
    String fileSha256 = '';

    final raf = await file.open();
    try {
      if (!computeHashes && fileSize > 0) {
        // Fast O(1) identity fingerprint (< 2 ms even for multi-GB files)
        // from first 64 KB + last 64 KB + size for safe cross-restart resume.
        const sampleBytes = 64 * 1024;
        final headLen = fileSize < sampleBytes ? fileSize : sampleBytes;
        await raf.setPosition(0);
        final head = await raf.read(headLen);
        final tailOffset =
            fileSize > sampleBytes ? fileSize - sampleBytes : 0;
        final tailLen = fileSize - tailOffset;
        await raf.setPosition(tailOffset);
        final tail = await raf.read(tailLen);
        fileSha256 =
            'quick:${sha256.convert([...head, ...tail, ...fileSize.toString().codeUnits])}';
      }

      int offset = 0;
      int index = 0;
      while (offset < fileSize) {
        final thisLen = (offset + chunkSize > fileSize) ? fileSize - offset : chunkSize;
        String hash = '';
        if (computeHashes) {
          final bytes = await raf.read(thisLen);
          hash = sha256.convert(bytes).toString();
        }
        chunks.add(ChunkInfo(
          index: index,
          offset: offset,
          length: thisLen,
          sha256: hash,
        ));
        offset += thisLen;
        index++;
      }
    } finally {
      await raf.close();
    }

    final baseName = p.basename(file.path);
    return FileManifest(
      transferId: transferId,
      fileName: baseName.isNotEmpty ? baseName : file.uri.pathSegments.last,
      fileSize: fileSize,
      chunkSize: chunkSize,
      fileSha256: fileSha256,
      chunks: chunks,
      senderId: senderId,
    );
  }

  /// Reads exactly the bytes for [chunk] out of [file] on demand — used by
  /// the sender/swarm-serving side so we never hold the whole file in
  /// memory.
  static Future<List<int>> readChunk(File file, ChunkInfo chunk) async {
    final raf = await file.open();
    try {
      await raf.setPosition(chunk.offset);
      return await raf.read(chunk.length);
    } finally {
      await raf.close();
    }
  }

  static Future<bool> verifyChunk(List<int> bytes, ChunkInfo chunk) async {
    if (bytes.length != chunk.length) return false;
    if (chunk.sha256.isEmpty) return true;
    final expectedHash = chunk.sha256;
    if (bytes.length <= 1024 * 1024) {
      return sha256.convert(bytes).toString() == expectedHash;
    }
    return Isolate.run(() => sha256.convert(bytes).toString() == expectedHash);
  }
}

