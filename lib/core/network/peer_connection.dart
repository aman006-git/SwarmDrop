import 'dart:async';
import 'dart:io';

import 'protocol.dart';
import 'tls_identity.dart';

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
  final String? peerFingerprint;
  final FrameReader _reader = FrameReader();
  StreamSubscription? _sub;
  DateTime lastReceivedAt = DateTime.now();
  bool _closed = false;
  static const int _kFlushWindowBytes = 6 * 1024 * 1024;

  final List<_PendingWrite> _controlQueue = [];
  final List<_PendingWrite> _dataQueue = [];
  bool _draining = false;
  int _unflushedDataBytes = 0;

  bool get isClosed => _closed;
  bool get isEncrypted => socket is SecureSocket;

  PeerConnection({
    required this.socket,
    required this.remoteId,
    String? peerFingerprint,
  }) : peerFingerprint = peerFingerprint ?? _extractPeerFingerprint(socket) {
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
              _unflushedDataBytes += op.bytes.length;
              if (op.flush || _unflushedDataBytes >= _kFlushWindowBytes) {
                _unflushedDataBytes = 0;
                await socket.flush();
              }
              op.completer?.complete(true);
            } catch (_) {
              _unflushedDataBytes = 0;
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
    return _enqueueChunk(transferId, chunkIndex, bytes, flush: true);
  }

  /// Sends a chunk with windowed TLS backpressure (flushes every ~6 MB rather
  /// than stalling after every single chunk) so disk reads, TLS encryption,
  /// and Wi-Fi transmission overlap continuously.
  Future<bool> sendChunkPipelined(
    String transferId,
    int chunkIndex,
    List<int> bytes,
  ) {
    return _enqueueChunk(transferId, chunkIndex, bytes, flush: false);
  }

  Future<bool> _enqueueChunk(
    String transferId,
    int chunkIndex,
    List<int> bytes, {
    required bool flush,
  }) {
    if (_closed) return Future.value(false);
    try {
      final completer = Completer<bool>();
      _dataQueue.add(_PendingWrite(
        encodeChunkFrame(transferId, chunkIndex, bytes),
        flush: flush,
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

  /// Abruptly terminates the underlying socket without waiting for an active
  /// flush or TLS close_notify handshake (used on engine shutdown/dispose).
  void destroy() {
    _closed = true;
    _failPendingWrites();
    unawaited(_sub?.cancel());
    _reader.close();
    try {
      socket.destroy();
    } catch (_) {}
  }

  static String? _extractPeerFingerprint(Socket socket) {
    if (socket is SecureSocket) {
      final cert = socket.peerCertificate;
      if (cert != null) {
        return TlsIdentity.certificateFingerprint(cert);
      }
    }
    return null;
  }

  static Future<PeerConnection> connect(
    String host,
    int port, {
    String remoteId = '',
    bool useTls = true,
    TlsIdentity? clientIdentity,
    String? expectedFingerprint,
    bool Function(String remoteId, String actualFingerprint)?
        onVerifyFingerprint,
  }) async {
    if (!useTls) {
      final socket = await Socket.connect(
        host,
        port,
        timeout: const Duration(seconds: 10),
      );
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      return PeerConnection(
        socket: socket,
        remoteId: remoteId,
      );
    }

    final ctx = SecurityContext(withTrustedRoots: false);
    String? verifiedFp;
    final socket = await SecureSocket.connect(
      host,
      port,
      context: ctx,
      timeout: const Duration(seconds: 10),
      onBadCertificate: (cert) {
        final actual = TlsIdentity.certificateFingerprint(cert);
        verifiedFp = actual;
        if (expectedFingerprint != null && expectedFingerprint.isNotEmpty) {
          return actual == expectedFingerprint;
        }
        if (onVerifyFingerprint != null && remoteId.isNotEmpty) {
          return onVerifyFingerprint(remoteId, actual);
        }
        return true;
      },
    );
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    final cert = socket.peerCertificate;
    if (cert != null) {
      verifiedFp = TlsIdentity.certificateFingerprint(cert);
    }
    return PeerConnection(
      socket: socket,
      remoteId: remoteId,
      peerFingerprint: verifiedFp,
    );
  }
}

/// Listens for inbound TLS peer connections (both "someone is sending me a
/// file" and "a swarm peer wants a chunk I have").
class PeerConnectionServer {
  SecureServerSocket? _server;
  StreamSubscription<SecureSocket>? _serverSub;
  ServerSocket? _fastServer;
  StreamSubscription<Socket>? _fastServerSub;
  final _incoming = StreamController<PeerConnection>.broadcast();
  TlsIdentity? _identity;

  Stream<PeerConnection> get incomingConnections => _incoming.stream;
  int get port => _server?.port ?? 0;
  int get fastPort => _fastServer?.port ?? 0;
  String get certFingerprint => _identity?.fingerprint ?? '';

  Future<int> start({
    int preferredPort = 51821,
    TlsIdentity? tlsIdentity,
  }) async {
    final identity = tlsIdentity ?? await TlsIdentity.generate();
    _identity = identity;
    final ctx = identity.buildServerContext();
    try {
      _server = await SecureServerSocket.bind(
        InternetAddress.anyIPv4,
        preferredPort,
        ctx,
      );
    } catch (_) {
      _server = await SecureServerSocket.bind(
        InternetAddress.anyIPv4,
        0,
        ctx,
      );
    }
    _serverSub = runZonedGuarded(
      () => _server!.listen(
        (socket) {
          try {
            socket.setOption(SocketOption.tcpNoDelay, true);
          } catch (_) {}
          if (!_incoming.isClosed) {
            _incoming.add(PeerConnection(socket: socket, remoteId: ''));
          } else {
            socket.destroy();
          }
        },
        onError: (_) {
          // Ignore rejected client TLS handshakes (e.g. mismatched pinning or scanners).
        },
        cancelOnError: false,
      ),
      (error, stack) {
        // Guard against async SocketException / HandshakeException emitted inside
        // dart:io SecureServerSocket's internal handshake zone when a peer drops.
      },
    );
    return _server!.port;
  }

  /// Starts an optional unencrypted plain-TCP listener for high-speed bulk
  /// transfers when Fast LAN Mode is enabled on trusted networks.
  Future<int> startFastServer({int preferredPort = 51822}) async {
    if (_fastServer != null) return _fastServer!.port;
    try {
      _fastServer =
          await ServerSocket.bind(InternetAddress.anyIPv4, preferredPort);
    } catch (_) {
      _fastServer = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    }
    _fastServerSub = _fastServer!.listen(
      (socket) {
        try {
          socket.setOption(SocketOption.tcpNoDelay, true);
        } catch (_) {}
        if (!_incoming.isClosed) {
          _incoming.add(PeerConnection(socket: socket, remoteId: ''));
        } else {
          socket.destroy();
        }
      },
      onError: (_) {},
      cancelOnError: false,
    );
    return _fastServer!.port;
  }

  Future<void> stopFastServer() async {
    await _fastServerSub?.cancel();
    _fastServerSub = null;
    await _fastServer?.close();
    _fastServer = null;
  }

  Future<void> stop() async {
    await stopFastServer();
    await _serverSub?.cancel();
    _serverSub = null;
    await _server?.close();
    _server = null;
    if (!_incoming.isClosed) {
      await _incoming.close();
    }
  }
}
