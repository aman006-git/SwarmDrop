import 'dart:async';
import 'dart:io';

import 'protocol.dart';

/// One live TCP connection to a peer, speaking the SwarmDrop frame
/// protocol. Used both for the sender<->receiver control/data channel and
/// for the direct receiver<->receiver swarm channels (same protocol on
/// both sides — a "peer" is a peer, sender or fellow swarm node).
class PeerConnection {
  final Socket socket;
  final String remoteId;
  final FrameReader _reader = FrameReader();
  StreamSubscription? _sub;

  PeerConnection({required this.socket, required this.remoteId}) {
    _sub = socket.listen(
      _reader.addData,
      onDone: () => _reader.close(),
      onError: (_) => _reader.close(),
      cancelOnError: true,
    );
  }

  Stream<Frame> get frames => _reader.frames;

  void sendJson(Map<String, dynamic> message) {
    socket.add(encodeJsonFrame(message));
  }

  void sendChunk(String transferId, int chunkIndex, List<int> bytes) {
    socket.add(encodeChunkFrame(transferId, chunkIndex, bytes));
  }

  Future<void> close() async {
    await _sub?.cancel();
    _reader.close();
    await socket.close();
  }

  static Future<PeerConnection> connect(String host, int port, {String remoteId = ''}) async {
    final socket = await Socket.connect(host, port, timeout: const Duration(seconds: 6));
    socket.setOption(SocketOption.tcpNoDelay, true);
    return PeerConnection(socket: socket, remoteId: remoteId);
  }
}

/// Listens for inbound peer connections (both "someone is sending me a
/// file" and "a swarm peer wants a chunk I have").
class PeerConnectionServer {
  ServerSocket? _server;
  final _incoming = StreamController<PeerConnection>.broadcast();

  Stream<PeerConnection> get incomingConnections => _incoming.stream;
  int get port => _server?.port ?? 0;

  Future<int> start({int preferredPort = 51821}) async {
    try {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, preferredPort);
    } catch (_) {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    }
    _server!.listen((socket) {
      socket.setOption(SocketOption.tcpNoDelay, true);
      _incoming.add(PeerConnection(socket: socket, remoteId: ''));
    });
    return _server!.port;
  }

  Future<void> stop() async {
    await _server?.close();
    await _incoming.close();
  }
}
