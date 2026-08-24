import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/file_manifest.dart';
import '../models/peer_info.dart';
import '../models/transfer_session.dart';
import '../network/peer_connection.dart';
import '../network/protocol.dart';
import '../storage/chunk_store.dart';
import 'file_chunker.dart';
import 'swarm_coordinator.dart';

/// How many chunk requests a receiving node keeps in flight at once, spread
/// across whichever swarm peers currently look like the best source.
/// Kept deliberately modest to avoid saturating the event loop with
/// concurrent large-buffer reads and socket writes.
const int _kRequestWindow = 4;

/// Orchestrates every role a node can play in a transfer:
///  - the original sender (owns the source file, seeds the swarm)
///  - a receiver (pulls missing chunks, writes them via [ChunkStore])
///  - a swarm relay (simultaneously serves chunks it already has to other
///    receivers, which is what turns "download" into "multicast")
///
/// One [TransferEngine] instance per app; it multiplexes many concurrent
/// transfers, each keyed by [FileManifest.transferId].
class TransferEngine {
  final String deviceId;
  final String deviceName;
  final DevicePlatform platform;

  final PeerConnectionServer server = PeerConnectionServer();

  final Map<String, TransferSession> _sessions = {};
  final Map<String, SwarmCoordinator> _swarms = {};
  final Map<String, File> _sourceFiles = {}; // sending role
  final Map<String, RandomAccessFile> _sourceRafs =
      {}; // cached RAF per source file
  final Map<String, Future<void>> _sourceReadQueues = {}; // sequentialized reads
  final Map<String, ChunkStore> _stores = {}; // receiving role
  final Map<String, Set<int>> _inFlight = {};
  final Map<PeerConnection, String> _connRemoteId = {};
  final Map<PeerConnection, String> _connRemoteName = {};

  /// Periodic timer that calls [_pump] for every active receiving session
  /// so stalled in-flight requests (>2 s timeout) are detected and
  /// re-requested even when no new chunk frames are arriving.
  Timer? _pumpTimer;

  final _updates = StreamController<TransferSession>.broadcast();
  Stream<TransferSession> get sessionUpdates => _updates.stream;

  /// Called when an inbound OFFER arrives, to decide where to save it.
  /// Defaults to accepting into [defaultSaveDir]; swap this for a real
  /// accept/reject prompt in the production UI.
  Future<String?> Function(FileManifest manifest, PeerInfo from)
      onIncomingOffer;
  void Function(String transferId)? onOfferCancelled;
  void Function(String remoteDeviceId)? onPeerActivity;
  void Function(String remoteDeviceId, String remoteDeviceName)? onPeerSelected;
  Future<bool> Function(PeerInfo requester)? onIncomingPairRequestPrompt;
  void Function(String remoteDeviceId, bool accepted)? onPairResponseReceived;
  void Function(String remoteDeviceId)? onPairRequestCancelled;
  void Function(String remoteDeviceId)? onPeerDisconnected;

  final String defaultSaveDir;

  TransferEngine({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.defaultSaveDir,
    Future<String?> Function(FileManifest, PeerInfo)? onIncomingOffer,
    this.onOfferCancelled,
    this.onPeerActivity,
    this.onPeerSelected,
    this.onIncomingPairRequestPrompt,
    this.onPairResponseReceived,
    this.onPairRequestCancelled,
    this.onPeerDisconnected,
  }) : onIncomingOffer = onIncomingOffer ?? ((m, p) async => null);

  Future<int> start() async {
    final port = await server.start();
    server.incomingConnections.listen(_handleConnection);
    return port;
  }

  /// Establishes an outbound TCP connection to [peer] and registers it with
  /// [_listen] so incoming frames (such as pairing responses) are handled.
  Future<PeerConnection> connectToPeer(PeerInfo peer) async {
    final conn = await PeerConnection.connect(
      peer.ip,
      peer.tcpPort,
      remoteId: peer.deviceId,
    );
    _connRemoteId[conn] = peer.deviceId;
    _listen(conn);
    return conn;
  }

  // ---------------------------------------------------------------------
  // SENDING
  // ---------------------------------------------------------------------

  /// Slices [file], then offers it to every peer in [targets]
  /// simultaneously. Each accepting peer joins the same swarm, so as soon
  /// as two receivers both have any chunks they begin trading directly.
  Future<TransferSession> sendFile(File file, List<PeerInfo> targets) async {
    final manifest =
        await FileChunker.buildManifest(file: file, senderId: deviceId);
    _sourceFiles[manifest.transferId] = file;

    final session = TransferSession(
      manifest: manifest,
      direction: TransferDirection.sending,
      savePath: file.path,
      haveBitset: null,
      status: TransferStatus.negotiating,
      bytesTransferred: 0,
    );
    for (var i = 0; i < manifest.chunkCount; i++) {
      session.haveBitset[i] = 1;
    }
    // Record intended receivers so we can auto-resume when they reconnect.
    for (final target in targets) {
      session.targetPeerIds.add(target.deviceId);
    }
    _sessions[manifest.transferId] = session;

    final swarm = SwarmCoordinator(manifest.transferId);
    _swarms[manifest.transferId] = swarm;
    swarm.recordBitfield(
        deviceId, List.generate(manifest.chunkCount, (i) => i));

    for (final target in targets) {
      unawaited(_offerTo(target, manifest, swarm, session));
    }

    session.status = TransferStatus.transferring;
    _emit(session);
    return session;
  }

  Future<void> _offerTo(
    PeerInfo target,
    FileManifest manifest,
    SwarmCoordinator swarm,
    TransferSession session,
  ) async {
    try {
      final conn = await PeerConnection.connect(target.ip, target.tcpPort,
          remoteId: target.deviceId);
      _connRemoteId[conn] = target.deviceId;
      _connRemoteName[conn] = target.deviceName;
      _listen(conn);

      await conn.sendJsonFlushed({
        'type': MsgType.hello,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform.name,
        'transferId': manifest.transferId,
      });

      // Manifest JSON is compact (~180B for any size) and flushed to socket
      await conn.sendJsonFlushed({'type': MsgType.offer, ...manifest.toJson()});
      swarm.addPeer(target, conn);
    } catch (e) {
      session.errorMessage = 'Failed to reach ${target.deviceName}: $e';
      session.status = TransferStatus.failed;
      _emit(session);
    }
  }

  /// Resumes an interrupted sender session by re-offering the same file
  /// (same transferId + manifest) to [target]. The receiver's resume path
  /// in [_onOffer] detects the existing paused session and skips the dialog.
  Future<void> resumeSendTo(String transferId, PeerInfo target) async {
    final session = _sessions[transferId];
    if (session == null) return;
    if (session.direction != TransferDirection.sending) return;
    if (session.status != TransferStatus.paused) return;

    final manifest = session.manifest;

    // Re-create the swarm for this transfer.
    final swarm = SwarmCoordinator(transferId);
    _swarms[transferId] = swarm;
    swarm.recordBitfield(
        deviceId, List.generate(manifest.chunkCount, (i) => i));

    session.status = TransferStatus.transferring;
    _emit(session, force: true);

    // Re-open the source RAF if it was closed.
    if (!_sourceRafs.containsKey(transferId)) {
      final src = _sourceFiles[transferId];
      if (src != null) {
        try {
          _sourceRafs[transferId] = await src.open();
        } catch (_) {}
      }
    }

    unawaited(_offerTo(target, manifest, swarm, session));
  }

  // ---------------------------------------------------------------------
  // INBOUND CONNECTION ROUTING
  // ---------------------------------------------------------------------

  void _handleConnection(PeerConnection conn) => _listen(conn);

  final Map<String, Map<int, DateTime>> _requestTimes = {};

  void _listen(PeerConnection conn) {
    conn.frames.listen((frame) async {
      final remoteId = _connRemoteId[conn];
      if (remoteId != null) {
        onPeerActivity?.call(remoteId);
      }
      if (frame.type == FrameType.chunk) {
        await _onChunkFrame(conn, decodeChunkFrame(frame.payload));
        return;
      }
      final msg = _decodeJson(frame.payload);
      if (msg == null) return;
      await _onJson(conn, msg);
    }, onDone: () {
      _connRemoteName.remove(conn);
      final id = _connRemoteId.remove(conn);
      if (id != null) {
        onPairRequestCancelled?.call(id);
        for (final s in _swarms.values) {
          s.removePeer(id);
        }
        final stillConnected = _connRemoteId.containsValue(id);
        if (!stillConnected) {
          onPeerDisconnected?.call(id);
        }
      }

      for (final transferId in List.of(_sessions.keys)) {
        final session = _sessions[transferId];
        final swarm = _swarms[transferId];
        if (session == null) continue;
        if (session.status != TransferStatus.transferring) continue;

        if (session.direction == TransferDirection.sending) {
          // ── Sender side: if all receivers have dropped, pause the session
          // (keep source file alive so chunks can be re-served on reconnect).
          final noReceivers = swarm == null || swarm.swarmSize == 0;
          if (noReceivers) {
            session.status = TransferStatus.paused;
            _swarms.remove(transferId);
            _inFlight.remove(transferId);
            _requestTimes.remove(transferId);
            // _sourceFiles and _sourceRafs kept intentionally for resume.
            _emit(session, force: true);
          }
          continue;
        }

        // ── Receiver side: check if any source remains for missing chunks.
        if (swarm == null) continue;
        final missing = session.missingChunks;
        if (missing.isEmpty) continue; // already complete

        final hasSources = missing.any(
          (i) => swarm.bestSourceFor(i, excludeId: deviceId) != null,
        );

        if (!hasSources) {
          // No reachable source left — suspend for later resumption.
          session.status = TransferStatus.paused;
          final store = _stores.remove(transferId);
          store?.suspend(); // async fire-and-forget — keeps files on disk
          _inFlight.remove(transferId);
          _requestTimes.remove(transferId);
          _emit(session, force: true);
          _maybeStopPumpTimer();
        } else {
          // Still have peers — clear in-flight and keep pumping.
          _inFlight[transferId]?.clear();
          _requestTimes[transferId]?.clear();
          _pump(transferId);
        }
      }
    });
  }

  Map<String, dynamic>? _decodeJson(List<int> payload) {
    try {
      return jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> _onJson(PeerConnection conn, Map<String, dynamic> msg) async {
    switch (msg['type']) {
      case MsgType.hello:
        final fromId = msg['deviceId'] as String;
        final devName = msg['deviceName'] as String? ?? 'Peer';
        _connRemoteId[conn] = fromId;
        _connRemoteName[conn] = devName;
        final helloTransferId = msg['transferId'] as String? ?? '';
        if (helloTransferId.isEmpty) {
          onPeerSelected?.call(fromId, devName);
        }
        break;

      case MsgType.pairRequest:
        final requesterId = msg['deviceId'] as String;
        final requesterName = msg['deviceName'] as String? ?? 'Unknown Device';
        final remoteIp = (conn.socket.remoteAddress).address;
        final remotePort = conn.socket.remotePort;
        final requesterPlatform = DevicePlatform.values.firstWhere(
          (p) => p.name == msg['platform'],
          orElse: () => DevicePlatform.unknown,
        );
        _connRemoteId[conn] = requesterId;
        _connRemoteName[conn] = requesterName;

        final requester = PeerInfo(
          deviceId: requesterId,
          deviceName: requesterName,
          platform: requesterPlatform,
          ip: remoteIp,
          tcpPort: remotePort,
        );

        final accepted = await (onIncomingPairRequestPrompt?.call(requester) ?? Future.value(false));
        conn.sendJson({
          'type': MsgType.pairResponse,
          'deviceId': deviceId,
          'accepted': accepted,
        });

        if (accepted) {
          onPairResponseReceived?.call(requesterId, true);
        } else {
          _connRemoteId.remove(conn);
          _connRemoteName.remove(conn);
          try {
            await conn.close();
          } catch (_) {}
        }
        break;

      case MsgType.pairResponse:
        final fromId = msg['deviceId'] as String;
        final accepted = msg['accepted'] as bool? ?? false;
        if (accepted) {
          _connRemoteId[conn] = fromId;
        } else {
          _connRemoteId.remove(conn);
          _connRemoteName.remove(conn);
          try {
            await conn.close();
          } catch (_) {}
        }
        onPairResponseReceived?.call(fromId, accepted);
        break;

      case MsgType.cancelPairRequest:
        final fromId = msg['deviceId'] as String;
        _connRemoteId.remove(conn);
        _connRemoteName.remove(conn);
        onPairRequestCancelled?.call(fromId);
        try {
          await conn.close();
        } catch (_) {}
        break;

      case MsgType.disconnect:
        final fromId = msg['deviceId'] as String;
        // Remove conn→id mapping BEFORE calling onPeerDisconnected so that
        // the socket's onDone (which fires right after the remote closes)
        // finds no remote ID and does NOT invoke onPeerDisconnected a second
        // time. Without this, recipient-initiated disconnects cause a double
        // cleanup on the initiator side.
        _connRemoteId.remove(conn);
        _connRemoteName.remove(conn);
        for (final s in _swarms.values) {
          s.removePeer(fromId);
        }
        onPeerDisconnected?.call(fromId);
        break;

      case MsgType.offer:
        await _onOffer(conn, msg);
        break;

      case MsgType.offerAccept:
        _onOfferAccept(conn, msg);
        break;

      case MsgType.bitfield:
        final tId = msg['transferId'] as String;
        final devId = msg['deviceId'] as String;
        final haveSet = List<int>.from(msg['have'] as List).toSet();
        _swarms[tId]?.recordBitfield(devId, haveSet.toList());
        _sessions[tId]?.peerHaveMap[devId] = haveSet;
        _updateSenderProgress(tId);
        break;

      case MsgType.have:
        _onHave(msg);
        break;

      case MsgType.peerList:
        await _onPeerList(msg);
        break;

      case MsgType.requestChunk:
        await _onRequestChunk(conn, msg);
        break;

      case MsgType.pause:
        final tId = msg['transferId'] as String?;
        if (tId != null) {
          final session = _sessions[tId];
          if (session != null && session.status == TransferStatus.transferring) {
            session.userPaused = true;
            session.status = TransferStatus.paused;
            _inFlight.remove(tId);
            _requestTimes.remove(tId);
            if (session.direction == TransferDirection.receiving) {
              final store = _stores.remove(tId);
              store?.suspend();
            }
            _maybeStopPumpTimer();
            _emit(session, force: true);
          }
        }
        break;

      case MsgType.resume:
        final tId = msg['transferId'] as String?;
        if (tId != null) {
          final session = _sessions[tId];
          if (session != null &&
              (session.status == TransferStatus.paused ||
                  session.status == TransferStatus.failed)) {
            session.userPaused = false;
            final devId = msg['deviceId'] as String?;
            if (devId != null && msg.containsKey('have')) {
              final haveSet = List<int>.from(msg['have'] as List).toSet();
              _swarms[tId]?.recordBitfield(devId, haveSet.toList());
              session.peerHaveMap[devId] = haveSet;
              _updateSenderProgress(tId);
            }
            if (session.direction == TransferDirection.sending) {
              if (!_sourceRafs.containsKey(tId)) {
                final src = _sourceFiles[tId];
                if (src != null) {
                  try {
                    _sourceRafs[tId] = await src.open();
                  } catch (_) {}
                }
              }
            } else {
              var store = _stores[tId];
              if (store == null && session.savePath.isNotEmpty) {
                store =
                    await ChunkStore.open(session.manifest, session.savePath);
                _stores[tId] = store;
              }
            }
            session.status = TransferStatus.transferring;
            _emit(session, force: true);
            if (session.direction == TransferDirection.receiving) {
              _startPumpTimer();
              _pump(tId);
            }
          }
        }
        break;

      case MsgType.cancel:
        final tId = msg['transferId'] as String?;
        if (tId != null) {
          final session = _sessions[tId];
          if (session != null) {
            session.status = TransferStatus.cancelled;
            _inFlight.remove(tId);
            _requestTimes.remove(tId);
            final store = _stores.remove(tId);
            store?.close();
            _sourceFiles.remove(tId);
            _swarms.remove(tId);
            _sessions.remove(tId);
            _emit(session);
          }
          onOfferCancelled?.call(tId);
        }
        break;
    }
  }

  // -- receiver side: a brand-new file is being offered to us (or re-offered
  //    after a connection loss to resume a paused session) ------------------

  Future<void> _onOffer(PeerConnection conn, Map<String, dynamic> msg) async {
    final manifest = FileManifest.fromJson(msg);
    final senderId = _connRemoteId[conn] ?? manifest.senderId;
    final senderName = _connRemoteName[conn] ?? 'Peer';
    final senderInfo = PeerInfo(
      deviceId: senderId,
      deviceName: senderName,
      platform: DevicePlatform.unknown,
      ip: (conn.socket.remoteAddress).address,
      tcpPort: conn.socket.remotePort,
    );

    await _acceptOffer(conn, manifest, senderInfo);
  }

  // -- common accept/reject path after manifest is fully assembled ----------

  Future<void> _acceptOffer(
    PeerConnection conn,
    FileManifest manifest,
    PeerInfo senderInfo,
  ) async {
    // ── Resume path ────────────────────────────────────────────────────────
    // If a session for this transferId already exists and is paused (i.e. the
    // connection dropped earlier but the user did NOT cancel), treat the new
    // offer as a reconnect and resume silently without showing the dialog.
    final existingSession = _sessions[manifest.transferId];
    if (existingSession != null &&
        existingSession.status == TransferStatus.paused) {
      // Re-open the ChunkStore from the .tmp + .swarmdrop on disk.
      final store = await ChunkStore.open(manifest, existingSession.savePath);
      _stores[manifest.transferId] = store;

      // Restore swarm with the reconnected sender as seed.
      final swarm = SwarmCoordinator(manifest.transferId);
      _swarms[manifest.transferId] = swarm;
      swarm.addPeer(senderInfo, conn,
          isSeed: true, chunkCount: manifest.chunkCount);
      _connRemoteId[conn] = senderInfo.deviceId;

      // Re-sync our have-bitset with the sender so it knows what to skip.
      conn.sendJson({
        'type': MsgType.offerAccept,
        'transferId': manifest.transferId,
        'deviceId': deviceId,
        'have': store.haveIndices,
      });

      existingSession.status = TransferStatus.transferring;
      _emit(existingSession, force: true);

      _startPumpTimer();
      _pump(manifest.transferId);
      return;
    }

    // ── Fresh-offer path ───────────────────────────────────────────────────
    final chosenPath = await onIncomingOffer(manifest, senderInfo);
    if (chosenPath == null) {
      conn.sendJson({
        'type': MsgType.cancel,
        'transferId': manifest.transferId,
      });
      return;
    }

    final store = await ChunkStore.open(manifest, chosenPath);
    _stores[manifest.transferId] = store;

    final session = TransferSession(
      manifest: manifest,
      direction: TransferDirection.receiving,
      savePath: chosenPath,
      haveBitset: store.haveBitset,
      status: TransferStatus.transferring,
    );
    session.recalculateBytesTransferred();
    _sessions[manifest.transferId] = session;

    final swarm = SwarmCoordinator(manifest.transferId);
    _swarms[manifest.transferId] = swarm;
    // Mark sender as seed node holding all chunks
    swarm.addPeer(senderInfo, conn,
        isSeed: true, chunkCount: manifest.chunkCount);
    _connRemoteId[conn] = senderInfo.deviceId;

    conn.sendJson({
      'type': MsgType.offerAccept,
      'transferId': manifest.transferId,
      'deviceId': deviceId,
      'have': store.haveIndices,
    });

    // Start the periodic pump timer if not already running.
    _startPumpTimer();

    _emit(session);
    _pump(manifest.transferId);
  }

  void _startPumpTimer() {
    _pumpTimer ??= Timer.periodic(const Duration(milliseconds: 500), (_) {
      for (final tId in List.of(_sessions.keys)) {
        final s = _sessions[tId];
        if (s != null &&
            s.direction == TransferDirection.receiving &&
            s.status == TransferStatus.transferring) {
          _pump(tId);
        }
      }
    });
  }

  // -- sender side: a target accepted our offer ---------------------------

  void _onOfferAccept(PeerConnection conn, Map<String, dynamic> msg) {
    final transferId = msg['transferId'] as String;
    final devId = msg['deviceId'] as String;
    final haveSet = List<int>.from(msg['have'] as List).toSet();
    final swarm = _swarms[transferId];
    swarm?.recordBitfield(devId, haveSet.toList());
    _sessions[transferId]?.peerHaveMap[devId] = haveSet;
    _updateSenderProgress(transferId);
  }

  // -- gossip: someone in the swarm just finished a chunk ------------------

  void _onHave(Map<String, dynamic> msg) {
    final transferId = msg['transferId'] as String;
    final devId = msg['deviceId'] as String;
    final chunkIdx = msg['chunkIndex'] as int;
    final swarm = _swarms[transferId];
    if (swarm == null) return;
    swarm.recordHaveAndBroadcast(
      devId,
      chunkIdx,
      excludeId: deviceId,
    );
    _sessions[transferId]
        ?.peerHaveMap
        .putIfAbsent(devId, () => <int>{})
        .add(chunkIdx);
    _updateSenderProgress(transferId);
    _pump(transferId); // a new source may now be available for a chunk we need
  }

  // -- peer exchange: connect directly to fellow swarm members ------------

  Future<void> _onPeerList(Map<String, dynamic> msg) async {
    final transferId = msg['transferId'] as String;
    final swarm = _swarms[transferId];
    if (swarm == null) {
      return;
    }

    for (final raw in (msg['peers'] as List)) {
      final info = PeerInfo.fromJson(Map<String, dynamic>.from(raw));
      if (info.deviceId == deviceId ||
          swarm.connectionFor(info.deviceId) != null) {
        continue;
      }
      try {
        final conn = await PeerConnection.connect(info.ip, info.tcpPort,
            remoteId: info.deviceId);
        _connRemoteId[conn] = info.deviceId;
        _listen(conn);
        conn.sendJson({
          'type': MsgType.hello,
          'deviceId': deviceId,
          'deviceName': deviceName,
          'platform': platform.name,
          'transferId': transferId,
        });
        swarm.addPeer(info, conn);
        final mine = _sessions[transferId];
        if (mine != null) {
          conn.sendJson({
            'type': MsgType.bitfield,
            'transferId': transferId,
            'deviceId': deviceId,
            'have': mine.haveIndices,
          });
        }
      } catch (_) {
        // Peer may have left; ignore and rely on future gossip.
      }
    }
  }

  // -- serving a chunk we hold (as original sender OR as swarm relay) -----

  Future<void> _onRequestChunk(
      PeerConnection conn, Map<String, dynamic> msg) async {
    final transferId = msg['transferId'] as String;
    final index = msg['chunkIndex'] as int;
    final session = _sessions[transferId];
    if (session == null || session.status == TransferStatus.cancelled) return;
    final manifest = session.manifest;

    final bytes = await _readLocalChunk(transferId, manifest, index);
    if (bytes != null) conn.sendChunk(transferId, index, bytes);
  }

  Future<List<int>?> _readLocalChunk(
      String transferId, FileManifest manifest, int index) async {
    final source = _sourceFiles[transferId];
    if (source != null) {
      // Sequentialize reads on the source file to prevent setPosition collision
      final prev = _sourceReadQueues[transferId] ?? Future.value();
      final completer = Completer<void>();
      _sourceReadQueues[transferId] = completer.future;

      try {
        await prev;
      } catch (_) {}

      try {
        RandomAccessFile? raf = _sourceRafs[transferId];
        if (raf == null) {
          raf = await source.open();
          _sourceRafs[transferId] = raf;
        }
        final chunk = manifest.chunks[index];
        await raf.setPosition(chunk.offset);
        final bytes = await raf.read(chunk.length);
        return bytes;
      } catch (_) {
        return null;
      } finally {
        completer.complete();
      }
    }
    final store = _stores[transferId];
    if (store != null && store.haveBitset[index] == 1) {
      return FileChunker.readChunk(store.activeFile, manifest.chunks[index]);
    }
    return null; // don't have it (yet)
  }

  // -- receiving a chunk's bytes --------------------------------------------

  Future<void> _onChunkFrame(PeerConnection conn, ChunkPayload payload) async {
    final session = _sessions[payload.transferId];
    final store = _stores[payload.transferId];
    if (session == null ||
        store == null ||
        session.status == TransferStatus.cancelled ||
        session.status == TransferStatus.paused) {
      return;
    }

    _inFlight[payload.transferId]?.remove(payload.chunkIndex);
    _requestTimes[payload.transferId]?.remove(payload.chunkIndex);

    final ok = await store.writeChunk(payload.chunkIndex, payload.bytes);
    if (!ok) {
      _pump(payload.transferId); // corrupt/mismatched — re-request elsewhere
      return;
    }

    session.markHave(payload.chunkIndex);
    _swarms[payload.transferId]
        ?.recordHaveAndBroadcast(deviceId, payload.chunkIndex);

    if (store.isComplete) {
      session.status = TransferStatus.completed;
      await store.finalize();
      // Stop the pump timer if no more active receiving sessions remain.
      _maybeStopPumpTimer();
      _emit(session, force: true);
    } else {
      _emit(session);
    }
    _pump(payload.transferId);
  }

  // -- the pull loop: keep [_kRequestWindow] chunk requests in flight,
  //    routed to whichever swarm peer currently looks best -----------------

  void _pump(String transferId) {
    final session = _sessions[transferId];
    final swarm = _swarms[transferId];
    if (session == null || swarm == null) {
      return;
    }
    if (session.direction != TransferDirection.receiving) {
      return;
    }
    if (session.status != TransferStatus.transferring) {
      return;
    }

    final inFlight = _inFlight.putIfAbsent(transferId, () => <int>{});
    final reqTimes =
        _requestTimes.putIfAbsent(transferId, () => <int, DateTime>{});

    // Timeout stalled in-flight requests (> 2 seconds)
    final now = DateTime.now();
    inFlight.removeWhere((index) {
      final reqTime = reqTimes[index];
      if (reqTime != null && now.difference(reqTime).inSeconds >= 2) {
        reqTimes.remove(index);
        return true;
      }
      return false;
    });

    final missing = session.missingChunks.where((i) => !inFlight.contains(i));

    for (final index in missing) {
      if (inFlight.length >= _kRequestWindow) {
        break;
      }
      final sourceId = swarm.bestSourceFor(index, excludeId: deviceId);
      if (sourceId == null) {
        continue;
      }
      final conn = swarm.connectionFor(sourceId);
      if (conn == null) {
        continue;
      }

      inFlight.add(index);
      reqTimes[index] = DateTime.now();
      conn.sendJson({
        'type': MsgType.requestChunk,
        'transferId': transferId,
        'chunkIndex': index,
      });
    }
  }

  void _updateSenderProgress(String transferId) {
    final session = _sessions[transferId];
    if (session == null || session.direction != TransferDirection.sending) {
      return;
    }

    int maxBytes = 0;
    for (final peerId in session.peerHaveMap.keys) {
      if (peerId == deviceId) {
        continue;
      }
      final haveChunks = session.peerHaveMap[peerId] ?? {};
      int peerBytes = 0;
      for (final chunkIdx in haveChunks) {
        if (chunkIdx < session.manifest.chunks.length) {
          peerBytes += session.manifest.chunks[chunkIdx].length;
        }
      }
      if (peerBytes > maxBytes) maxBytes = peerBytes;
    }

    session.bytesTransferred = maxBytes;
    if (maxBytes >= session.manifest.fileSize &&
        session.manifest.fileSize > 0) {
      session.status = TransferStatus.completed;
    }
    _emit(session);
  }

  void pauseTransfer(String transferId) {
    final session = _sessions[transferId];
    if (session == null) {
      return;
    }
    if (session.status == TransferStatus.completed ||
        session.status == TransferStatus.cancelled) {
      return;
    }

    session.userPaused = true;
    session.status = TransferStatus.paused;
    _inFlight.remove(transferId);
    _requestTimes.remove(transferId);

    // Broadcast pause to ALL connected swarm peers
    final swarm = _swarms[transferId];
    if (swarm != null) {
      for (final conn in swarm.allConnections) {
        try {
          conn.sendJson({
            'type': MsgType.pause,
            'transferId': transferId,
            'deviceId': deviceId,
          });
        } catch (_) {}
      }
    }

    if (session.direction == TransferDirection.receiving) {
      final store = _stores.remove(transferId);
      store?.suspend(); // persist bitset
    }

    _maybeStopPumpTimer();
    _emit(session, force: true);
  }

  Future<void> resumeTransfer(String transferId) async {
    final session = _sessions[transferId];
    if (session == null) {
      return;
    }
    if (session.status != TransferStatus.paused &&
        session.status != TransferStatus.failed) {
      return;
    }

    session.userPaused = false;
    session.status = TransferStatus.transferring;
    _emit(session, force: true);

    if (session.direction == TransferDirection.sending) {
      // Re-open source RAF if needed
      if (!_sourceRafs.containsKey(transferId)) {
        final src = _sourceFiles[transferId];
        if (src != null) {
          try {
            _sourceRafs[transferId] = await src.open();
          } catch (_) {}
        }
      }
      // Broadcast resume to connected swarm peers
      final swarm = _swarms[transferId];
      if (swarm != null) {
        for (final conn in swarm.allConnections) {
          try {
            conn.sendJson({
              'type': MsgType.resume,
              'transferId': transferId,
              'deviceId': deviceId,
            });
          } catch (_) {}
        }
      }
    } else {
      // Receiving role: re-open ChunkStore if needed
      var store = _stores[transferId];
      if (store == null && session.savePath.isNotEmpty) {
        store = await ChunkStore.open(session.manifest, session.savePath);
        _stores[transferId] = store;
      }

      final swarm = _swarms[transferId];
      if (swarm != null) {
        for (final conn in swarm.allConnections) {
          try {
            conn.sendJson({
              'type': MsgType.resume,
              'transferId': transferId,
              'deviceId': deviceId,
              'have': store?.haveIndices ?? session.haveIndices,
            });
          } catch (_) {}
        }
      }

      _startPumpTimer();
      _pump(transferId);
    }
  }

  /// Re-establishes a direct receiver->sender connection if the socket was
  /// lost while paused, allowing the receiver to resume seamlessly.
  Future<void> reconnectReceiverToSender(
      String transferId, PeerInfo senderPeer) async {
    final session = _sessions[transferId];
    if (session == null) return;
    final swarm =
        _swarms.putIfAbsent(transferId, () => SwarmCoordinator(transferId));

    if (swarm.connectionFor(senderPeer.deviceId) != null) return;

    try {
      final conn = await PeerConnection.connect(
        senderPeer.ip,
        senderPeer.tcpPort,
        remoteId: senderPeer.deviceId,
      );
      _connRemoteId[conn] = senderPeer.deviceId;
      _listen(conn);

      var store = _stores[transferId];
      if (store == null && session.savePath.isNotEmpty) {
        store = await ChunkStore.open(session.manifest, session.savePath);
        _stores[transferId] = store;
      }

      conn.sendJson({
        'type': MsgType.hello,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform.name,
        'transferId': transferId,
      });

      conn.sendJson({
        'type': MsgType.offerAccept,
        'transferId': transferId,
        'deviceId': deviceId,
        'have': store?.haveIndices ?? session.haveIndices,
      });

      swarm.addPeer(senderPeer, conn,
          isSeed: true, chunkCount: session.manifest.chunkCount);
    } catch (_) {}
  }

  void cancelTransfer(String transferId) {
    final session = _sessions[transferId];
    if (session == null) return;

    session.status = TransferStatus.cancelled;
    _emit(session);

    // Broadcast cancel to ALL connected swarm peers (not just peerHaveMap,
    // which may be empty if the receiver hasn't sent a bitfield yet).
    final swarm = _swarms[transferId];
    if (swarm != null) {
      for (final conn in swarm.allConnections) {
        try {
          conn.sendJson({
            'type': MsgType.cancel,
            'transferId': transferId,
          });
        } catch (_) {}
      }
    }

    _inFlight.remove(transferId);
    _requestTimes.remove(transferId);

    final store = _stores.remove(transferId);
    if (store != null) {
      // Active session: close() deletes .tmp + .swarmdrop.
      store.close();
    } else if (session.direction == TransferDirection.receiving &&
        session.savePath.isNotEmpty) {
      // Paused session: the store was already removed from _stores during
      // suspend(), but the .tmp and .swarmdrop files are still on disk.
      // Delete them explicitly so no debris is left.
      ChunkStore.deleteOrphanedFiles(session.savePath);
    }

    _sourceRafs.remove(transferId)?.close();
    _sourceFiles.remove(transferId);
    _sourceReadQueues.remove(transferId);
    _swarms.remove(transferId);
    _sessions.remove(transferId);

    _maybeStopPumpTimer();
  }

  /// Stops the periodic pump timer when there are no more active
  /// receiving sessions that need it.
  void _maybeStopPumpTimer() {
    final hasActiveReceiving = _sessions.values.any(
      (s) =>
          s.direction == TransferDirection.receiving &&
          s.status == TransferStatus.transferring,
    );
    if (!hasActiveReceiving) {
      _pumpTimer?.cancel();
      _pumpTimer = null;
    }
  }

  final Map<String, DateTime> _lastEmitTimes = {};

  void _emit(TransferSession session, {bool force = false}) {
    final now = DateTime.now();
    final tId = session.manifest.transferId;
    final lastTime = _lastEmitTimes[tId];

    if (force ||
        session.status == TransferStatus.completed ||
        session.status == TransferStatus.cancelled ||
        session.status == TransferStatus.failed ||
        lastTime == null ||
        now.difference(lastTime).inMilliseconds >= 250) {
      _lastEmitTimes[tId] = now;
      _updates.add(session);
    }
  }

  /// Disconnects any active TCP connection(s) associated with [remoteId].
  Future<void> disconnectPeer(String remoteId) async {
    final connsToDisconnect = <PeerConnection>[];
    for (final entry in _connRemoteId.entries) {
      if (entry.value == remoteId) {
        connsToDisconnect.add(entry.key);
      }
    }
    for (final conn in connsToDisconnect) {
      _connRemoteId.remove(conn);
      try {
        conn.sendJson({
          'type': MsgType.disconnect,
          'deviceId': deviceId,
        });
      } catch (_) {}
      try {
        await conn.close();
      } catch (_) {}
    }
    for (final s in _swarms.values) {
      s.removePeer(remoteId);
    }
  }

  TransferSession? sessionFor(String transferId) => _sessions[transferId];

  Future<void> dispose() async {
    _pumpTimer?.cancel();
    _pumpTimer = null;
    for (final raf in _sourceRafs.values) {
      try {
        await raf.close();
      } catch (_) {}
    }
    _sourceRafs.clear();
    for (final s in _swarms.values) {
      s.dispose();
    }
    await server.stop();
    await _updates.close();
  }
}
