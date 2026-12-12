import 'dart:async';
import 'dart:io';

import 'protocol.dart';

class _PendingWrite {
  final List<int> bytes;
  final bool flush;
  final Completer<bool>? completer;

  _PendingWrite(this.bytes, {this.flush = false, this.completer});
}

/// One live TCP connection to a peer, speaking the SwarmDrop frame
/// protocol. Used both for the sender<->receiver control/data channel and
/// for the direct receiver<->receiver swarm channels (same protocol on
/// both sides — a "peer" is a peer, sender or fellow swarm node).
class PeerConnection {
  final Socket socket;
  final String remoteId;
  final FrameReader _reader = FrameReader();
  StreamSubscription? _sub;
  DateTime lastReceivedAt = DateTime.now();
  bool _closed = false;
  final List<_PendingWrite> _controlQueue = [];
  final List<_PendingWrite> _dataQueue = [];
  bool _draining = false;

  bool get isClosed => _closed;

  PeerConnection({required this.socket, required this.remoteId}) {
    // Increase receive/send buffer for large file transfers
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    _sub = socket.listen(
      (data) {
        lastReceivedAt = DateTime.now();
        _reader.addData(data);
      },
      onDone: () {
        _closed = true;
        _failPendingWrites();
        _reader.close();
      },
      onError: (_) {
        _closed = true;
        _failPendingWrites();
        _reader.close();
      },
      cancelOnError: true,
    );
  }

  Stream<Frame> get frames => _reader.frames;

  void _failPendingWrites() {
    for (final op in _controlQueue) {
      if (op.completer != null && !op.completer!.isCompleted) {
        op.completer!.complete(false);
      }
    }
    _controlQueue.clear();
    for (final op in _dataQueue) {
      if (op.completer != null && !op.completer!.isCompleted) {
        op.completer!.complete(false);
      }
    }
    _dataQueue.clear();
  }

  void _drainWrites() {
    if (_draining) return;
    _draining = true;
    () async {
      try {
        while (!_closed &&
            (_controlQueue.isNotEmpty || _dataQueue.isNotEmpty)) {
          if (_controlQueue.isNotEmpty) {
            final batch = List<_PendingWrite>.of(_controlQueue);
            _controlQueue.clear();
            bool needFlush = false;
            try {
              for (final op in batch) {
                socket.add(op.bytes);
                if (op.flush) needFlush = true;
              }
              if (needFlush) {
                await socket.flush();
              }
              for (final op in batch) {
                op.completer?.complete(true);
              }
            } catch (_) {
              for (final op in batch) {
                if (op.completer != null && !op.completer!.isCompleted) {
                  op.completer!.complete(false);
                }
              }
              break;
            }
          } else {
            final op = _dataQueue.removeAt(0);
            try {
              socket.add(op.bytes);
              if (op.flush) {
                await socket.flush();
              }
              op.completer?.complete(true);
            } catch (_) {
              if (op.completer != null && !op.completer!.isCompleted) {
                op.completer!.complete(false);
              }
              break;
            }
          }
        }
      } finally {
        _draining = false;
        if (_closed) {
          _failPendingWrites();
        } else if (_controlQueue.isNotEmpty || _dataQueue.isNotEmpty) {
          _drainWrites();
        }
      }
    }();
  }

  bool sendJson(Map<String, dynamic> message) {
    if (_closed) return false;
    try {
      _controlQueue.add(_PendingWrite(encodeJsonFrame(message)));
      _drainWrites();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Sends a potentially-large JSON message with backpressure: waits for the
  /// socket's output buffer to drain before returning. Use this for OFFER
  /// frames which can be tens of kilobytes for large files.
  Future<bool> sendJsonFlushed(Map<String, dynamic> message) {
    if (_closed) return Future.value(false);
    try {
      final completer = Completer<bool>();
      _controlQueue.add(_PendingWrite(
        encodeJsonFrame(message),
        flush: true,
        completer: completer,
      ));
      _drainWrites();
      return completer.future;
    } catch (_) {
      return Future.value(false);
    }
  }

  void sendChunk(String transferId, int chunkIndex, List<int> bytes) {
    if (_closed) return;
    try {
      _dataQueue.add(
          _PendingWrite(encodeChunkFrame(transferId, chunkIndex, bytes)));
      _drainWrites();
    } catch (_) {}
  }

  Future<bool> sendChunkFlushed(
    String transferId,
    int chunkIndex,
    List<int> bytes,
  ) {
    if (_closed) return Future.value(false);
    try {
      final completer = Completer<bool>();
      _dataQueue.add(_PendingWrite(
        encodeChunkFrame(transferId, chunkIndex, bytes),
        flush: true,
        completer: completer,
      ));
      _drainWrites();
      return completer.future;
    } catch (_) {
      return Future.value(false);
    }
  }

  Future<void> close() async {
    _closed = true;
    _failPendingWrites();
    await _sub?.cancel();
    _reader.close();
    try {
      await socket.close();
    } catch (_) {}
  }

  static Future<PeerConnection> connect(String host, int port,
      {String remoteId = ''}) async {
    final socket = await Socket.connect(host, port,
        timeout: const Duration(seconds: 10));
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    return PeerConnection(socket: socket, remoteId: remoteId);
  }
}

/// Listens for inbound peer connections (both "someone is sending me a
/// file" and "a swarm peer wants a chunk I have").
class PeerConnectionServer {
  ServerSocket? _server;
  StreamSubscription<Socket>? _serverSub;
  final _incoming = StreamController<PeerConnection>.broadcast();

  Stream<PeerConnection> get incomingConnections => _incoming.stream;
  int get port => _server?.port ?? 0;

  Future<int> start({int preferredPort = 51821}) async {
    try {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, preferredPort);
    } catch (_) {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    }
    _serverSub = _server!.listen((socket) {
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      if (!_incoming.isClosed) {
        _incoming.add(PeerConnection(socket: socket, remoteId: ''));
      } else {
        socket.destroy();
      }
    });
    return _server!.port;
  }

  Future<void> stop() async {
    await _serverSub?.cancel();
    _serverSub = null;
    await _server?.close();
    _server = null;
    if (!_incoming.isClosed) {
      await _incoming.close();
    }
  }
}
