/// Metadata for a single fixed-size slice of a file being transferred.
///
/// [index] is the chunk's position in the manifest (0-based, contiguous).
/// [offset]/[length] describe its byte range within the original file.
/// [sha256] is the hex-encoded digest of exactly those bytes and is what
/// makes the transfer "mathematically" resumable + verifiable: a receiver
/// (or swarm peer) can prove it holds a chunk without re-sending it, and a
/// corrupted chunk can be detected and re-requested instead of restarting
/// the whole file.
class ChunkInfo {
  final int index;
  final int offset;
  final int length;
  final String sha256;

  const ChunkInfo({
    required this.index,
    required this.offset,
    required this.length,
    required this.sha256,
  });

  Map<String, dynamic> toJson() => {
        'i': index,
        'o': offset,
        'l': length,
        'h': sha256,
      };

  factory ChunkInfo.fromJson(Map<String, dynamic> json) => ChunkInfo(
        index: json['i'] as int,
        offset: json['o'] as int,
        length: json['l'] as int,
        sha256: json['h'] as String,
      );
}
