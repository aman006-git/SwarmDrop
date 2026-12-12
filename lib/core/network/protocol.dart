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
  static const String offer = 'OFFER'; // sender -> receiver: FileManifest header
  static const String offerChunks = 'OFFER_CHUNKS'; // follow-up chunk batch for large files
  static const String offerAccept = 'OFFER_ACCEPT'; // receiver -> sender
  static const String offerReject = 'OFFER_REJECT';
  static const String bitfield = 'BITFIELD'; // full "chunks I have" snapshot
  static const String have = 'HAVE'; // gossip: "I just got chunk N"
  static const String peerList = 'PEER_LIST'; // swarm peer-exchange
  static const String requestChunk = 'REQUEST_CHUNK';
  static const String pause = 'PAUSE'; // user pause
  static const String resume = 'RESUME'; // user resume
  static const String cancel = 'CANCEL';
  static const String complete = 'COMPLETE';
  static const String error = 'ERROR';
  static const String pairRequest = 'PAIR_REQUEST';
  static const String pairResponse = 'PAIR_RESPONSE';
  static const String cancelPairRequest = 'CANCEL_PAIR_REQUEST';
  static const String disconnect = 'DISCONNECT';
  static const String turnYield = 'TURN_YIELD';
  static const String textSnippet = 'TEXT_SNIPPET';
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
  if (payload.length < 8) {
    throw ProtocolException(
        'Chunk frame too short: ${payload.length} bytes');
  }
  final bd = ByteData.sublistView(payload);
  final idLen = bd.getUint32(0, Endian.big);
  if (idLen > payload.length - 8) {
    throw ProtocolException(
        'Invalid transferId length $idLen in ${payload.length}-byte chunk frame');
  }
  final String id;
  try {
    id = utf8.decode(Uint8List.sublistView(payload, 4, 4 + idLen));
  } catch (e) {
    throw ProtocolException('Invalid UTF-8 transferId: $e');
  }
  final idx = bd.getUint32(4 + idLen, Endian.big);
  final bytes = Uint8List.sublistView(payload, 4 + idLen + 4);
  return ChunkPayload(id, idx, bytes);
}

const int kMaxFrameSize = 16 * 1024 * 1024; // 16 MB safety limit

class ProtocolException implements Exception {
  final String message;
  ProtocolException(this.message);
  @override
  String toString() => 'ProtocolException: $message';
}

/// High-performance stream frame reassembler for TCP byte streams.
/// Uses an expandable, self-compacting internal buffer to completely eliminate
/// intermediate byte array allocations and garbage collection spikes when receiving
/// large files.
class FrameReader {
  Uint8List _buf = Uint8List(8 * 1024 * 1024);
  int _writeOffset = 0;
  int _readOffset = 0;
  final _controller = StreamController<Frame>();

  Stream<Frame> get frames => _controller.stream;

  void addData(List<int> data) {
    if (data.isEmpty || _controller.isClosed) return;

    // Compact if needed or grow buffer
    final needed = _writeOffset + data.length;
    if (needed > _buf.length) {
      if (_readOffset > 0) {
        final unread = _writeOffset - _readOffset;
        if (unread > 0) {
          _buf.setRange(0, unread, _buf, _readOffset);
        }
        _writeOffset = unread;
        _readOffset = 0;
      }
      if (_writeOffset + data.length > _buf.length) {
        int newCap = _buf.length * 2;
        while (newCap < _writeOffset + data.length) {
          newCap *= 2;
        }
        final newBuf = Uint8List(newCap);
        if (_writeOffset > 0) {
          newBuf.setRange(0, _writeOffset, _buf);
        }
        _buf = newBuf;
      }
    }

    _buf.setRange(_writeOffset, _writeOffset + data.length, data);
    _writeOffset += data.length;
    _drain();
  }

  void _drain() {
    while (!_controller.isClosed && _writeOffset - _readOffset >= 4) {
      final len = ByteData.sublistView(_buf, _readOffset, _readOffset + 4)
          .getUint32(0, Endian.big);
      if (len <= 0 || len > kMaxFrameSize) {
        if (!_controller.isClosed) {
          _controller.addError(ProtocolException('Invalid frame length: $len'));
          close();
        }
        return;
      }
      if (_writeOffset - _readOffset < 4 + len) {
        break; // Wait for more data
      }

      final type = _buf[_readOffset + 4];
      final rawSlice = Uint8List.sublistView(
        _buf, _readOffset + 5, _readOffset + 4 + len,
      );
      final payload = type == FrameType.chunk
          ? Uint8List.fromList(rawSlice) // copy: chunk handler is async
          : rawSlice; // zero-copy: JSON handler is small and fast
      if (!_controller.isClosed) {
        _controller.add(Frame(type, payload));
      }

      _readOffset += 4 + len;
    }

    // Zero-cost offset reset when entire buffer has been consumed
    if (_readOffset >= _writeOffset) {
      _readOffset = 0;
      _writeOffset = 0;
    }
  }

  void close() {
    if (!_controller.isClosed) {
      _controller.close();
    }
  }
}
