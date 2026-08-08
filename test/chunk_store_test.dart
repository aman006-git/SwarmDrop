import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:swarmdrop/core/models/chunk_info.dart';
import 'package:swarmdrop/core/models/file_manifest.dart';
import 'package:swarmdrop/core/storage/chunk_store.dart';

void main() {
  group('ChunkStore Tests', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('chunk_store_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('ChunkStore write and resume state without file truncation', () async {
      final chunkData1 = List<int>.generate(100, (i) => i);
      final chunkData2 = List<int>.generate(100, (i) => i + 10);

      final chunk1Hash = sha256.convert(chunkData1).toString();
      final chunk2Hash = sha256.convert(chunkData2).toString();

      final manifest = FileManifest(
        transferId: 't-123',
        fileName: 'test.bin',
        fileSize: 200,
        chunkSize: 100,
        fileSha256: 'dummy',
        chunks: [
          ChunkInfo(index: 0, offset: 0, length: 100, sha256: chunk1Hash),
          ChunkInfo(index: 1, offset: 100, length: 100, sha256: chunk2Hash),
        ],
        senderId: 's-1',
      );

      final destPath = '${tempDir.path}/test.bin';

      // 1. Initial open and write chunk 0
      final store1 = await ChunkStore.open(manifest, destPath);
      final writeResult = await store1.writeChunk(0, chunkData1);
      expect(writeResult, isTrue);
      expect(store1.haveBitset[0], equals(1));
      expect(store1.haveBitset[1], equals(0));
      await store1.suspend();

      // 2. Re-open (Resume path)
      final store2 = await ChunkStore.open(manifest, destPath);
      expect(store2.haveBitset[0], equals(1)); // First chunk preserved
      expect(store2.haveBitset[1], equals(0));

      // 3. Write chunk 1 and finalize
      final writeResult2 = await store2.writeChunk(1, chunkData2);
      expect(writeResult2, isTrue);
      expect(store2.isComplete, isTrue);

      await store2.finalize();

      final resultFile = File(destPath);
      expect(await resultFile.length(), equals(200));
      final writtenBytes = await resultFile.readAsBytes();
      expect(writtenBytes.sublist(0, 100), equals(chunkData1));
      expect(writtenBytes.sublist(100, 200), equals(chunkData2));
    });
  });
}
