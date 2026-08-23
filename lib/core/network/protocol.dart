import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

/// SwarmDrop wire protocol
/// =========================
/// Discovery happens over UDP broadcast (see discovery_service.dart).
/// Everything else — control messages AND binary chunk payloads — travels
/// over a single TCP connection per peer-pair, multiplexed by a simple
/// length-prefixed frame:
///
///   [4 bytes big-endian frame length N] [1 byte FrameType] [N-1 bytes payload]
///
/// Two payload shapes:
///  * FrameType.json    -> payload is UTF-8 JSON (control messages below)
///  * FrameType.chunk    -> payload is [4B transferId len][transferId utf8]
///                          [4B chunkIndex][raw chunk bytes]
///
/// Keeping chunk bytes in the same framed stream (rather than a side
/// channel) keeps NAT/firewall traversal on Wi-Fi simple: one socket,
/// one port, per connection.
class FrameType {
  static const int json = 0x01;
  static const int chunk = 0x02;
}

/// JSON control message "type" field values.
abstract class MsgType {
  static const String hello = 'HELLO'; // handshake: deviceId/name/platform
  static const String offer = 'OFFER'; // sender -> receiver: FileManifest
  static const String offerAccept = 'OFFER_ACCEPT'; // receiver -> sender
  static const String offerReject = 'OFFER_REJECT';
  static const String bitfield = 'BITFIELD'; // full "chunks I have" snapshot
  static const String have = 'HAVE'; // gossip: "I just got chunk N"
  static const String peerList = 'PEER_LIST'; // swarm peer-exchange
  static const String requestChunk = 'REQUEST_CHUNK';
  static const String cancel = 'CANCEL';
  static const String complete = 'COMPLETE';
  static const String error = 'ERROR';
  static const String pairRequest = 'PAIR_REQUEST';
  static const String pairResponse = 'PAIR_RESPONSE';
  static const String cancelPairRequest = 'CANCEL_PAIR_REQUEST';
  static const String disconnect = 'DISCONNECT';
}

class Frame {
  final int type;
  final Uint8List payload;
  const Frame(this.type, this.payload);
}

/// Encodes a JSON control message into a ready-to-write frame.
Uint8List encodeJsonFrame(Map<String, dynamic> message) {
  final body = utf8.encode(jsonEncode(message));
  return _wrap(FrameType.json, body);
}

/// Encodes a raw chunk payload (transferId + chunk index + bytes) into a single
/// contiguous Uint8List buffer with zero intermediate array copies.
Uint8List encodeChunkFrame(String transferId, int chunkIndex, List<int> bytes) {
  final idBytes = utf8.encode(transferId);
  final bodyLen = 4 + idBytes.length + 4 + bytes.length;
  final totalPayloadLen = 1 + bodyLen;
  final frame = Uint8List(4 + totalPayloadLen);
  final bd = ByteData.sublistView(frame);
  bd.setUint32(0, totalPayloadLen, Endian.big);
  frame[4] = FrameType.chunk;
  bd.setUint32(5, idBytes.length, Endian.big);
  frame.setRange(9, 9 + idBytes.length, idBytes);
  bd.setUint32(9 + idBytes.length, chunkIndex, Endian.big);
  frame.setRange(13 + idBytes.length, frame.length, bytes);
  return frame;
}

Uint8List _wrap(int type, List<int> body) {
  final totalPayloadLen = 1 + body.length;
  final frame = Uint8List(4 + totalPayloadLen);
  final bd = ByteData.sublistView(frame);
  bd.setUint32(0, totalPayloadLen, Endian.big);
  frame[4] = type;
  frame.setRange(5, frame.length, body);
  return frame;
}

/// Decoded chunk-frame payload.
class ChunkPayload {
  final String transferId;
  final int chunkIndex;
  final Uint8List bytes;
  const ChunkPayload(this.transferId, this.chunkIndex, this.bytes);
}

ChunkPayload decodeChunkFrame(Uint8List payload) {
  final bd = ByteData.sublistView(payload);
  final idLen = bd.getUint32(0, Endian.big);
  final id = utf8.decode(Uint8List.sublistView(payload, 4, 4 + idLen));
  final idx = bd.getUint32(4 + idLen, Endian.big);
  final bytes = Uint8List.sublistView(payload, 4 + idLen + 4);
  return ChunkPayload(id, idx, bytes);
}

const int kMaxFrameSize = 10 * 1024 * 1024; // 10 MB safety limit

class ProtocolException implements Exception {
  final String message;
  ProtocolException(this.message);
  @override
  String toString() => 'ProtocolException: $message';
}

/// Incrementally reassembles frames from a raw byte stream (TCP gives no
/// message boundaries, so every socket's byte stream is piped through one
/// of these). Feed bytes in via [addData]; complete frames come out of
/// [frames].
class FrameReader {
  Uint8List _buffer = Uint8List(0);
  final _controller = StreamController<Frame>();

  Stream<Frame> get frames => _controller.stream;

  void addData(List<int> data) {
    if (data.isEmpty) return;
    if (_buffer.isEmpty) {
      if (data is Uint8List) {
        _buffer = data;
      } else {
        _buffer = Uint8List.fromList(data);
      }
    } else {
      final merged = Uint8List(_buffer.length + data.length);
      merged.setRange(0, _buffer.length, _buffer);
      merged.setRange(_buffer.length, merged.length, data);
      _buffer = merged;
    }
    _drain();
  }

  void _drain() {
    int offset = 0;
    while (_buffer.length - offset >= 4) {
      final len = ByteData.sublistView(_buffer, offset, offset + 4).getUint32(0, Endian.big);
      if (len <= 0 || len > kMaxFrameSize) {
        _controller.addError(ProtocolException('Invalid frame length: $len'));
        close();
        return;
      }
      if (_buffer.length - offset < 4 + len) {
        break; // Wait for more data
      }

      final type = _buffer[offset + 4];
      final payload = Uint8List.sublistView(_buffer, offset + 5, offset + 4 + len);
      _controller.add(Frame(type, payload));

      offset += 4 + len;
    }

    if (offset > 0) {
      if (offset >= _buffer.length) {
        _buffer = Uint8List(0);
      } else {
        _buffer = Uint8List.sublistView(_buffer, offset);
      }
    }
  }

  void close() => _controller.close();
}
