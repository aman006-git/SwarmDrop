import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:swarmdrop/core/network/protocol.dart';

void main() {
  group('Protocol Framing & Encoding Tests', () {
    test('encodeJsonFrame and FrameReader reassembly', () async {
      final reader = FrameReader();
      final msg = {'type': MsgType.hello, 'deviceId': 'test-123', 'deviceName': 'Device'};
      final encoded = encodeJsonFrame(msg);

      late Frame receivedFrame;
      reader.frames.listen((frame) {
        receivedFrame = frame;
      });

      reader.addData(encoded);
      await Future.delayed(const Duration(milliseconds: 10));

      expect(receivedFrame.type, equals(FrameType.json));
      final decodedMsg = jsonDecode(utf8.decode(receivedFrame.payload)) as Map<String, dynamic>;
      expect(decodedMsg['type'], equals(MsgType.hello));
      expect(decodedMsg['deviceId'], equals('test-123'));
    });

    test('encodeChunkFrame and decodeChunkFrame', () {
      const transferId = 'transfer-abc';
      const chunkIndex = 42;
      final data = [1, 2, 3, 4, 5, 6, 7, 8];

      final encoded = encodeChunkFrame(transferId, chunkIndex, data);
      expect(encoded.length, equals(4 + 1 + 4 + transferId.length + 4 + data.length));

      final payloadBytes = encoded.sublist(5);
      final decoded = decodeChunkFrame(payloadBytes);

      expect(decoded.transferId, equals(transferId));
      expect(decoded.chunkIndex, equals(chunkIndex));
      expect(decoded.bytes, equals(Uint8List.fromList(data)));
    });

    test('FrameReader handles fragmented chunks', () async {
      final reader = FrameReader();
      final msg = {'type': MsgType.have, 'transferId': 't1', 'chunkIndex': 5};
      final encoded = encodeJsonFrame(msg);

      final List<Frame> receivedFrames = [];
      reader.frames.listen(receivedFrames.add);

      // Split into two packet fragments
      final part1 = encoded.sublist(0, 3);
      final part2 = encoded.sublist(3);

      reader.addData(part1);
      expect(receivedFrames.isEmpty, isTrue);

      reader.addData(part2);
      await Future.delayed(const Duration(milliseconds: 10));
      expect(receivedFrames.length, equals(1));
    });
  });
}
