import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:swarmdrop/core/transfer/file_chunker.dart';

void main() {
  group('FileChunker Tests', () {
    late Directory tempDir;
    late File testFile;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('file_chunker_test_');
      testFile = File('${tempDir.path}/sample.txt');
      final content = List<int>.generate(2500, (i) => (i % 256));
      await testFile.writeAsBytes(content);
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('buildManifest chunks file accurately', () async {
      final manifest = await FileChunker.buildManifest(
        file: testFile,
        senderId: 'sender-1',
        chunkSize: 1000,
      );

      expect(manifest.fileSize, equals(2500));
      expect(manifest.chunkSize, equals(1000));
      expect(manifest.chunkCount, equals(3));
      expect(manifest.chunks[0].length, equals(1000));
      expect(manifest.chunks[1].length, equals(1000));
      expect(manifest.chunks[2].length, equals(500));
    });

    test('readChunk and verifyChunk', () async {
      final manifest = await FileChunker.buildManifest(
        file: testFile,
        senderId: 'sender-1',
        chunkSize: 1000,
      );

      final chunk0Bytes = await FileChunker.readChunk(testFile, manifest.chunks[0]);
      expect(chunk0Bytes.length, equals(1000));
      expect(await FileChunker.verifyChunk(chunk0Bytes, manifest.chunks[0]), isTrue);

      // Verify corrupted bytes fail verification
      final corrupted = List<int>.from(chunk0Bytes)..[0] = (chunk0Bytes[0] ^ 0xFF);
      expect(await FileChunker.verifyChunk(corrupted, manifest.chunks[0]), isFalse);
    });

    test('getAdaptiveChunkSize scales adaptively based on file size tiers', () {
      // < 20 MB -> 512 KB
      expect(getAdaptiveChunkSize(10 * 1024 * 1024), equals(512 * 1024));
      expect(getAdaptiveChunkSize(19 * 1024 * 1024), equals(512 * 1024));

      // 20 MB to < 100 MB -> 1 MB
      expect(getAdaptiveChunkSize(20 * 1024 * 1024), equals(1024 * 1024));
      expect(getAdaptiveChunkSize(80 * 1024 * 1024), equals(1024 * 1024));

      // >= 100 MB -> 2 MB (optimal for duplex Wi-Fi interleaving)
      expect(getAdaptiveChunkSize(100 * 1024 * 1024), equals(2 * 1024 * 1024));
      expect(getAdaptiveChunkSize(350 * 1024 * 1024), equals(2 * 1024 * 1024));
      expect(getAdaptiveChunkSize(500 * 1024 * 1024), equals(2 * 1024 * 1024));
      expect(getAdaptiveChunkSize(1024 * 1024 * 1024), equals(2 * 1024 * 1024));
      expect(getAdaptiveChunkSize(4 * 1024 * 1024 * 1024), equals(2 * 1024 * 1024));
    });
  });
}
