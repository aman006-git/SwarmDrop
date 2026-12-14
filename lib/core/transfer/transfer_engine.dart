import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/file_manifest.dart';
import '../models/peer_info.dart';
import '../models/text_snippet.dart';
import '../models/transfer_session.dart';
import '../network/peer_connection.dart';
import '../network/protocol.dart';
import '../network/tls_identity.dart';
import '../storage/chunk_store.dart';
import 'file_chunker.dart';
import 'swarm_coordinator.dart';

const int kMaxSnippetBytes = 256 * 1024;

/// Request window sizing: keep TLS + Wi-Fi pipelines saturated without
/// unbounded queueing.
const int _kDefaultRequestWindow = 6;

int _getRequestWindow(int fileSize, int chunkSize,
    {bool isMultiTransfer = false}) {
  if (isMultiTransfer) {
    // During an active TDD turn only one direction transmits at a time, so a
    // 2-3 chunk pipeline saturates Wi-Fi while draining quickly at turn end.
    return chunkSize <= 512 * 1024 ? 3 : 2;
  }
  return _kDefaultRequestWindow;
}

enum _TurnPhase { pulling, draining, yielding }

class _PeerTurnState {
  _TurnPhase phase;
  Timer? turnTimer;
  Timer? drainTimer;
  Timer? watchdogTimer;

  _PeerTurnState(this.phase);

  void cancelTimers() {
    turnTimer?.cancel();
    turnTimer = null;
    drainTimer?.cancel();
    drainTimer = null;
    watchdogTimer?.cancel();
    watchdogTimer = null;
  }
}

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
  String deviceName;
  final DevicePlatform platform;

  final PeerConnectionServer server = PeerConnectionServer();

  final Map<String, TransferSession> _sessions = {};
  final Map<String, SwarmCoordinator> _swarms = {};
  final Map<String, File> _sourceFiles = {}; // sending role
  final Map<String, RandomAccessFile> _sourceRafs =
      {}; // cached RAF per source file
  final Map<String, Future<void>> _sourceReadQueues = {}; // sequentialized reads
  final Map<String, Future<void>> _transferSendQueues = {}; // sequentialized chunk sends per-transfer (not per-connection) for fair bidirectional airtime
  final Map<String, Set<int>> _senderSentChunks = {}; // real-time upload progress tracking
  final Map<String, ChunkStore> _stores = {}; // receiving role
  final Map<String, Future<ChunkStore?>> _storeOpenFutures = {};
  final Map<String, Set<int>> _inFlight = {};
  final Map<String, Set<int>> _writingChunks = {};
  final Map<String, Map<int, String>> _inFlightSources = {};
  final Map<PeerConnection, Set<String>> _pendingChunkSends = {};
  final Map<String, int> _pendingOffers = {};
  final Map<PeerConnection, String> _connRemoteId = {};
  final Map<PeerConnection, String> _connRemoteName = {};
  final Map<PeerConnection, String> _pendingPairRequests = {};
  final Map<String, _PeerTurnState> _turnStates = {};
  final Set<String> _remotelyPausedOfferIds = {};
  final Duration bidirectionalTurnDuration;
  StreamSubscription<PeerConnection>? _serverSub;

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
  void Function(TextSnippetItem snippet)? onTextSnippetReceived;

  final String defaultSaveDir;
  bool encryptFileTransfers;
  TlsIdentity? _tlsIdentity;
  final Map<String, String> _knownPeerFingerprints = {};
  bool Function(String remoteDeviceId, String actualFingerprint,
      {bool isPairing})? onVerifyPeerCertificate;
  void Function(String remoteDeviceId, String? fingerprint)?
      onPeerFingerprintVerified;

  String get certFingerprint => _tlsIdentity?.fingerprint ?? '';
  int get advertisedFastPort => encryptFileTransfers ? 0 : server.fastPort;

  void updateDeviceName(String newName) {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    deviceName = trimmed;
    for (final session in _sessions.values) {
      if (session.peerNames.containsKey(deviceId)) {
        session.peerNames[deviceId] = trimmed;
      }
    }
  }

  TransferEngine({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.defaultSaveDir,
    this.encryptFileTransfers = false,
    TlsIdentity? tlsIdentity,
    this.bidirectionalTurnDuration = const Duration(milliseconds: 1800),
    Future<String?> Function(FileManifest, PeerInfo)? onIncomingOffer,
    this.onOfferCancelled,
    this.onPeerActivity,
    this.onPeerSelected,
    this.onIncomingPairRequestPrompt,
    this.onPairResponseReceived,
    this.onPairRequestCancelled,
    this.onPeerDisconnected,
    this.onTextSnippetReceived,
    this.onVerifyPeerCertificate,
    this.onPeerFingerprintVerified,
  })  : _tlsIdentity = tlsIdentity,
        onIncomingOffer = onIncomingOffer ?? ((m, p) async => null);

  Future<int> start() async {
    _tlsIdentity ??= await TlsIdentity.generate(commonName: deviceId);
    final port = await server.start(tlsIdentity: _tlsIdentity);
    if (!encryptFileTransfers) {
      await server.startFastServer();
    }
    _serverSub = server.incomingConnections.listen(_handleConnection);
    return port;
  }

  Future<void> setEncryptFileTransfers(bool enabled) async {
    encryptFileTransfers = enabled;
    if (enabled) {
      await server.stopFastServer();
    } else {
      await server.startFastServer();
    }
  }

  Future<PeerConnection> _connectForData(PeerInfo peer) async {
    if (!encryptFileTransfers && peer.fastPort > 0) {
      try {
        return await PeerConnection.connect(
          peer.ip,
          peer.fastPort,
          remoteId: peer.deviceId,
          useTls: false,
        );
      } catch (_) {
        // Fallback to TLS if the peer closed fastPort (e.g. just enabled TLS).
      }
    }
    return _connectSecure(peer);
  }

  Future<PeerConnection> _connectSecure(PeerInfo peer,
      {bool isPairing = false}) async {
    final pinned = peer.certFingerprint.isNotEmpty
        ? peer.certFingerprint
        : _knownPeerFingerprints[peer.deviceId];
    final conn = await PeerConnection.connect(
      peer.ip,
      peer.tcpPort,
      remoteId: peer.deviceId,
      clientIdentity: _tlsIdentity,
      expectedFingerprint: pinned,
      onVerifyFingerprint: (id, actual) {
        if (onVerifyPeerCertificate != null) {
          return onVerifyPeerCertificate!(id, actual, isPairing: isPairing);
        }
        return true;
      },
    );
    final actualFp = conn.peerFingerprint;
    if (actualFp != null && actualFp.isNotEmpty) {
      _knownPeerFingerprints[peer.deviceId] = actualFp;
      onPeerFingerprintVerified?.call(peer.deviceId, actualFp);
    }
    return conn;
  }

  bool _verifyInboundPeer(PeerConnection conn, String remoteId,
      {bool isPairing = false}) {
    if (!conn.isEncrypted) {
      // Pairing always requires TLS; data connections on plain TCP are only
      // accepted when Fast LAN Mode is enabled locally.
      return !isPairing && !encryptFileTransfers;
    }
    final fp = conn.peerFingerprint;
    if (fp == null || fp.isEmpty) return true;
    final expected = _knownPeerFingerprints[remoteId];
    if (!isPairing && expected != null && expected.isNotEmpty && expected != fp) {
      return false;
    }
    if (onVerifyPeerCertificate != null &&
        !onVerifyPeerCertificate!(remoteId, fp, isPairing: isPairing)) {
      return false;
    }
    _knownPeerFingerprints[remoteId] = fp;
    onPeerFingerprintVerified?.call(remoteId, fp);
    return true;
  }

  /// Establishes an outbound TLS connection to [peer] and registers it with
  /// [_listen] so incoming frames (such as pairing responses) are handled.
  Future<PeerConnection> connectToPeer(PeerInfo peer,
      {bool isPairing = false}) async {
    final conn = await _connectSecure(peer, isPairing: isPairing);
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
  Future<TransferSession> sendFile(
    File file,
    List<PeerInfo> targets, {
    String relativePath = '',
    String? batchId,
    int? batchCount,
    int? batchTotalBytes,
  }) async {
    final baseManifest =
        await FileChunker.buildManifest(file: file, senderId: deviceId);
    final manifest = (relativePath.isEmpty &&
            batchId == null &&
            batchCount == null &&
            batchTotalBytes == null)
        ? baseManifest
        : FileManifest(
            transferId: baseManifest.transferId,
            fileName: baseManifest.fileName,
            fileSize: baseManifest.fileSize,
            chunkSize: baseManifest.chunkSize,
            fileSha256: baseManifest.fileSha256,
            chunks: baseManifest.chunks,
            senderId: baseManifest.senderId,
            relativePath: relativePath,
            batchId: batchId,
            batchCount: batchCount,
            batchTotalBytes: batchTotalBytes,
          );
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

    if (targets.isEmpty) {
      session.status = TransferStatus.failed;
      session.errorMessage = 'No target devices selected';
      _emit(session, force: true);
      return session;
    }

    _pendingOffers[manifest.transferId] = targets.length;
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
    PeerConnection? conn;
    try {
      conn = await _connectForData(target);
      _connRemoteId[conn] = target.deviceId;
      _connRemoteName[conn] = target.deviceName;
      _listen(conn);

      final helloOk = await conn.sendJsonFlushed({
        'type': MsgType.hello,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform.name,
        'tcpPort': server.port,
        if (advertisedFastPort > 0) 'fastPort': advertisedFastPort,
        'transferId': manifest.transferId,
      });
      if (!helloOk) {
        throw const SocketException('Failed to send HELLO');
      }

      // Manifest JSON is compact (~180B for any size) and flushed to socket
      final offerOk = await conn.sendJsonFlushed({
        'type': MsgType.offer,
        'tcpPort': server.port,
        if (advertisedFastPort > 0) 'fastPort': advertisedFastPort,
        ...manifest.toJson(),
      });
      if (!offerOk) {
        throw const SocketException('Failed to send OFFER');
      }
      swarm.addPeer(target, conn, sendPeerList: false);
      if (session.status == TransferStatus.paused) {
        conn.sendJson({
          'type': MsgType.pause,
          'transferId': manifest.transferId,
          'deviceId': deviceId,
        });
      } else if (session.status == TransferStatus.cancelled) {
        conn.sendJson({
          'type': MsgType.cancel,
          'transferId': manifest.transferId,
        });
        await conn.close();
      }
    } catch (e) {
      if (conn != null) {
        _connRemoteId.remove(conn);
        _connRemoteName.remove(conn);
        await conn.close();
      }
      final remaining = (_pendingOffers[manifest.transferId] ?? 1) - 1;
      _pendingOffers[manifest.transferId] = remaining < 0 ? 0 : remaining;
      if (remaining <= 0 &&
          swarm.swarmSize == 0 &&
          session.status != TransferStatus.cancelled) {
        session.errorMessage = 'Failed to reach ${target.deviceName}: $e';
        session.status = TransferStatus.failed;
        _emit(session, force: true);
      }
      return;
    }
    final remaining = (_pendingOffers[manifest.transferId] ?? 1) - 1;
    _pendingOffers[manifest.transferId] = remaining < 0 ? 0 : remaining;
  }

  /// Resumes an interrupted sender session by re-offering the same file
  /// (same transferId + manifest) to [target]. The receiver's resume path
  /// in [_onOffer] detects the existing paused session and skips the dialog.
  Future<void> resumeSendTo(String transferId, PeerInfo target) async {
    final session = _sessions[transferId];
    if (session == null) return;
    if (session.direction != TransferDirection.sending) return;
    if (session.status != TransferStatus.paused &&
        session.status != TransferStatus.failed) {
      return;
    }

    final manifest = session.manifest;

    // Reuse existing swarm if present so live peers aren't dropped.
    final swarm = _swarms.putIfAbsent(transferId, () {
      final s = SwarmCoordinator(transferId);
      s.recordBitfield(
          deviceId, List.generate(manifest.chunkCount, (i) => i));
      return s;
    });

    session.errorMessage = null;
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

    _pendingOffers[transferId] = (_pendingOffers[transferId] ?? 0) + 1;
    unawaited(_offerTo(target, manifest, swarm, session));
  }

  // ---------------------------------------------------------------------
  // INBOUND CONNECTION ROUTING
  // ---------------------------------------------------------------------

  void _handleConnection(PeerConnection conn) {
    if (encryptFileTransfers && !conn.isEncrypted) {
      conn.destroy();
      return;
    }
    _listen(conn);
  }

  final Map<String, Map<int, DateTime>> _requestTimes = {};

  void _listen(PeerConnection conn) {
    conn.frames.listen((frame) {
      final remoteId = _connRemoteId[conn];
      if (remoteId != null) {
        onPeerActivity?.call(remoteId);
      }
      if (frame.type == FrameType.chunk) {
        // Fire-and-forget: process each incoming chunk concurrently so the
        // stream listener is not blocked while a chunk is being written to disk.
        () async {
          try {
            await _onChunkFrame(conn, decodeChunkFrame(frame.payload));
          } catch (_) {
            await conn.close();
          }
        }();
        return;
      }
      final msg = _decodeJson(frame.payload);
      if (msg == null) return;
      () async {
        try {
          await _onJson(conn, msg);
        } catch (_) {
          // Ignore malformed control payload without crashing the app.
        }
      }();
    }, onError: (_) {
      conn.close();
    }, onDone: () {
      _connRemoteName.remove(conn);
      _pendingChunkSends.remove(conn);
      final pendingPairId = _pendingPairRequests.remove(conn);
      if (pendingPairId != null) {
        onPairRequestCancelled?.call(pendingPairId);
      }
      final id = _connRemoteId.remove(conn);
      if (id != null) {
        for (final s in _swarms.values) {
          s.removeConnection(conn);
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
          final noReceivers = (swarm == null || swarm.swarmSize == 0) &&
              (_pendingOffers[transferId] ?? 0) == 0;
          if (noReceivers) {
            session.status = TransferStatus.paused;
            _swarms.remove(transferId);
            _inFlight.remove(transferId);
            _writingChunks.remove(transferId);
            _inFlightSources.remove(transferId);
            _requestTimes.remove(transferId);
            unawaited(_closeSourceRaf(transferId));
            _emit(session, force: true);
            _refreshAllTurnStates();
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
          _writingChunks.remove(transferId);
          _inFlightSources.remove(transferId);
          _requestTimes.remove(transferId);
          _emit(session, force: true);
          _maybeStopPumpTimer();
          _refreshAllTurnStates();
        } else {
          // Still have peers — clear in-flight and keep pumping.
          _inFlight[transferId]?.clear();
          _inFlightSources[transferId]?.clear();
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
        if (!_verifyInboundPeer(conn, fromId)) {
          await conn.close();
          break;
        }
        final devName = msg['deviceName'] as String? ?? 'Peer';
        final remotePort = (msg['tcpPort'] as num?)?.toInt() ?? 51821;
        _connRemoteId[conn] = fromId;
        _connRemoteName[conn] = devName;

        // If this HELLO is for an active swarm we already participate in
        // (e.g. an inbound peer-exchange connection from another receiver),
        // register the connection in that swarm and exchange our bitfield.
        final helloTid = msg['transferId'] as String?;
        if (helloTid != null && helloTid.isNotEmpty) {
          final swarm = _swarms[helloTid];
          final session = _sessions[helloTid];
          if (swarm != null &&
              session != null &&
              swarm.connectionFor(fromId) == null) {
            final peerPlatform = DevicePlatform.values.firstWhere(
              (p) => p.name == msg['platform'],
              orElse: () => DevicePlatform.unknown,
            );
            String remoteIp = '';
            try {
              remoteIp = conn.socket.remoteAddress.address;
            } catch (_) {}
            swarm.addPeer(
              PeerInfo(
                deviceId: fromId,
                deviceName: devName,
                platform: peerPlatform,
                ip: remoteIp,
                tcpPort: remotePort,
                fastPort: (msg['fastPort'] as num?)?.toInt() ?? 0,
                certFingerprint: _knownPeerFingerprints[fromId] ?? '',
              ),
              conn,
              sendPeerList: false,
            );
            conn.sendJson({
              'type': MsgType.bitfield,
              'transferId': helloTid,
              'deviceId': deviceId,
              'have': session.haveIndices,
            });
            _emit(session, force: true);
          }
        }

        // Always notify the service so the peer is marked connected regardless
        // of whether this is a pairing HELLO or a transfer HELLO.
        onPeerSelected?.call(fromId, devName);
        break;

      case MsgType.pairRequest:
        final requesterId = msg['deviceId'] as String;
        if (!_verifyInboundPeer(conn, requesterId, isPairing: true)) {
          await conn.close();
          break;
        }
        final requesterName = msg['deviceName'] as String? ?? 'Unknown Device';
        final remoteIp = (conn.socket.remoteAddress).address;
        final remotePort = (msg['tcpPort'] as num?)?.toInt() ?? 51821;
        final requesterPlatform = DevicePlatform.values.firstWhere(
          (p) => p.name == msg['platform'],
          orElse: () => DevicePlatform.unknown,
        );
        _connRemoteId[conn] = requesterId;
        _connRemoteName[conn] = requesterName;
        _pendingPairRequests[conn] = requesterId;

        final requester = PeerInfo(
          deviceId: requesterId,
          deviceName: requesterName,
          platform: requesterPlatform,
          ip: remoteIp,
          tcpPort: remotePort,
          certFingerprint: conn.peerFingerprint ?? '',
        );

        final accepted = await (onIncomingPairRequestPrompt?.call(requester) ?? Future.value(false));
        final stillPending = _pendingPairRequests.remove(conn) != null &&
            _connRemoteId[conn] == requesterId;
        if (!stillPending) {
          break;
        }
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
        _pendingPairRequests.remove(conn);
        _connRemoteId.remove(conn);
        _connRemoteName.remove(conn);
        onPairRequestCancelled?.call(fromId);
        try {
          await conn.close();
        } catch (_) {}
        break;

      case MsgType.disconnect:
        final fromId = msg['deviceId'] as String;
        _pendingPairRequests.remove(conn);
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

      case MsgType.offerReject:
        _onOfferReject(conn, msg);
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
        _onHave(conn, msg);
        break;

      case MsgType.peerList:
        await _onPeerList(msg);
        break;

      case MsgType.requestChunk:
        await _onRequestChunk(conn, msg);
        break;

      case MsgType.turnYield:
        final fromId = (msg['deviceId'] as String?) ?? _connRemoteId[conn];
        if (fromId != null) {
          _onTurnYield(fromId);
        }
        break;

      case MsgType.pause:
        final tId = msg['transferId'] as String?;
        if (tId != null) {
          final session = _sessions[tId];
          if (session == null) {
            _remotelyPausedOfferIds.add(tId);
          } else if (session.status == TransferStatus.transferring ||
              session.status == TransferStatus.negotiating) {
            session.userPaused = true;
            session.status = TransferStatus.paused;
            _inFlight.remove(tId);
            _writingChunks.remove(tId);
            _inFlightSources.remove(tId);
            _requestTimes.remove(tId);
            if (session.direction == TransferDirection.receiving) {
              final store = _stores.remove(tId);
              store?.suspend();
            } else {
              unawaited(_closeSourceRaf(tId));
            }
            _maybeStopPumpTimer();
            _emit(session, force: true);
            _refreshAllTurnStates();
          }
        }
        break;

      case MsgType.resume:
        final tId = msg['transferId'] as String?;
        if (tId != null) {
          _remotelyPausedOfferIds.remove(tId);
          final session = _sessions[tId];
          if (session != null &&
              (session.status == TransferStatus.paused ||
                  session.status == TransferStatus.failed)) {
            session.userPaused = false;
            session.status = TransferStatus.transferring;
            final devId = msg['deviceId'] as String?;
            if (session.direction == TransferDirection.sending && devId != null) {
              final swarm = _swarms.putIfAbsent(tId, () {
                final s = SwarmCoordinator(tId);
                s.recordBitfield(
                    deviceId, List.generate(session.manifest.chunkCount, (i) => i));
                return s;
              });
              if (swarm.connectionFor(devId) != conn) {
                String remoteIp = '';
                try {
                  remoteIp = conn.socket.remoteAddress.address;
                } catch (_) {}
                swarm.addPeer(
                  PeerInfo(
                    deviceId: devId,
                    deviceName: _connRemoteName[conn] ?? 'Peer',
                    platform: DevicePlatform.unknown,
                    ip: remoteIp,
                    tcpPort: (msg['tcpPort'] as num?)?.toInt() ?? 51821,
                  ),
                  conn,
                  sendPeerList: false,
                );
              }
            } else if (session.direction == TransferDirection.receiving &&
                devId != null) {
              final swarm = _swarms.putIfAbsent(
                  tId, () => SwarmCoordinator(tId));
              if (swarm.connectionFor(devId) != conn) {
                String remoteIp = '';
                try {
                  remoteIp = conn.socket.remoteAddress.address;
                } catch (_) {}
                swarm.addPeer(
                  PeerInfo(
                    deviceId: devId,
                    deviceName: _connRemoteName[conn] ?? 'Peer',
                    platform: DevicePlatform.unknown,
                    ip: remoteIp,
                    tcpPort: (msg['tcpPort'] as num?)?.toInt() ?? 51821,
                  ),
                  conn,
                  isSeed: devId == session.manifest.senderId,
                  chunkCount: session.manifest.chunkCount,
                  sendPeerList: false,
                );
              }
            }
            if (devId != null && msg.containsKey('have')) {
              final haveSet = List<int>.from(msg['have'] as List).toSet();
              _swarms[tId]?.recordBitfield(devId, haveSet.toList());
              session.peerHaveMap[devId] = haveSet;
              _updateSenderProgress(tId);
            }
            if (session.direction == TransferDirection.sending) {
              await _ensureSourceRafOpen(tId);
            } else {
              await _ensureChunkStoreOpen(tId, session);
            }
            if (session.status != TransferStatus.transferring) {
              break;
            }
            _emit(session, force: true);
            _refreshAllTurnStates();
            if (session.direction == TransferDirection.receiving) {
              _startPumpTimer();
              _pump(tId);
            }
          } else if (session != null &&
              session.direction == TransferDirection.receiving &&
              session.status == TransferStatus.transferring) {
            final devId = msg['deviceId'] as String?;
            if (devId != null) {
              final swarm = _swarms[tId];
              if (swarm != null && swarm.connectionFor(devId) != conn) {
                String remoteIp = '';
                try {
                  remoteIp = conn.socket.remoteAddress.address;
                } catch (_) {}
                swarm.addPeer(
                  PeerInfo(
                    deviceId: devId,
                    deviceName: _connRemoteName[conn] ?? 'Peer',
                    platform: DevicePlatform.unknown,
                    ip: remoteIp,
                    tcpPort: (msg['tcpPort'] as num?)?.toInt() ?? 51821,
                  ),
                  conn,
                  isSeed: devId == session.manifest.senderId,
                  chunkCount: session.manifest.chunkCount,
                  sendPeerList: false,
                );
              }
            }
            _startPumpTimer();
            _pump(tId);
          } else if (session != null &&
              session.direction == TransferDirection.sending &&
              session.status == TransferStatus.transferring) {
            final devId = msg['deviceId'] as String?;
            if (devId != null && msg.containsKey('have')) {
              final haveSet = List<int>.from(msg['have'] as List).toSet();
              _swarms[tId]?.recordBitfield(devId, haveSet.toList());
              session.peerHaveMap[devId] = haveSet;
              _updateSenderProgress(tId);
            }
          }
        }
        break;

      case MsgType.cancel:
        final tId = msg['transferId'] as String?;
        if (tId != null) {
          final keepPartial = msg['keepPartial'] as bool? ?? false;
          final session = _sessions.remove(tId);
          _pendingOffers.remove(tId);
          _inFlight.remove(tId);
          _writingChunks.remove(tId);
          _inFlightSources.remove(tId);
          _requestTimes.remove(tId);
          _transferSendQueues.remove(tId);
          final store = _stores.remove(tId);
          if (keepPartial) {
            store?.suspend();
          } else if (store != null) {
            store.close();
          } else if (session != null &&
              session.direction == TransferDirection.receiving &&
              session.savePath.isNotEmpty) {
            ChunkStore.deleteOrphanedFiles(session.savePath);
          }
          unawaited(_closeSourceRaf(tId));
          _sourceFiles.remove(tId);
          _sourceReadQueues.remove(tId);
          _senderSentChunks.remove(tId);
          _swarms.remove(tId);
          if (session != null) {
            session.status = TransferStatus.cancelled;
            _emit(session, force: true);
            _refreshAllTurnStates();
          } else {
            if (!_updates.isClosed) {
              _updates.add(TransferSession(
                manifest: FileManifest(
                  transferId: tId,
                  fileName: '',
                  fileSize: 0,
                  chunkSize: 0,
                  fileSha256: '',
                  chunks: const [],
                  senderId: '',
                ),
                direction: TransferDirection.receiving,
                savePath: '',
                status: TransferStatus.cancelled,
              ));
            }
          }
          onOfferCancelled?.call(tId);
        }
        break;

      case MsgType.textSnippet:
        final rawText = msg['text'];
        if (rawText is! String || rawText.trim().isEmpty) break;
        if (utf8.encode(rawText).length > kMaxSnippetBytes) break;
        final fromId = (msg['senderId'] as String?) ?? _connRemoteId[conn] ?? '';
        final fromName = (msg['senderName'] as String?) ??
            _connRemoteName[conn] ??
            'Peer';
        final snippetId = (msg['snippetId'] as String?) ??
            DateTime.now().microsecondsSinceEpoch.toString();
        onTextSnippetReceived?.call(TextSnippetItem(
          id: snippetId,
          senderId: fromId,
          senderName: fromName,
          text: rawText,
          timestamp: DateTime.now(),
          isOutgoing: false,
        ));
        break;
    }
  }

  // -- receiver side: a brand-new file is being offered to us (or re-offered
  //    after a connection loss to resume a paused session) ------------------

  Future<void> _onOffer(PeerConnection conn, Map<String, dynamic> msg) async {
    final manifest = FileManifest.fromJson(msg);
    if (manifest.fileSize < 0 ||
        (manifest.fileSize > 0 &&
            (manifest.chunkSize <= 0 || manifest.chunks.isEmpty))) {
      conn.sendJson({
        'type': MsgType.offerReject,
        'transferId': manifest.transferId,
        'deviceId': deviceId,
      });
      return;
    }
    final senderId = _connRemoteId[conn] ?? manifest.senderId;
    final senderName = _connRemoteName[conn] ?? 'Peer';
    final serverPort = (msg['tcpPort'] as num?)?.toInt() ?? 51821;
    final serverFastPort = (msg['fastPort'] as num?)?.toInt() ?? 0;
    final senderInfo = PeerInfo(
      deviceId: senderId,
      deviceName: senderName,
      platform: DevicePlatform.unknown,
      ip: (conn.socket.remoteAddress).address,
      tcpPort: serverPort,
      fastPort: serverFastPort,
    );

    await _acceptOffer(conn, manifest, senderInfo);
  }

  // -- common accept/reject path after manifest is fully assembled ----------

  TransferSession? _findMatchingPausedReceivingSession(
      FileManifest incoming, String senderId) {
    for (final s in _sessions.values) {
      if (s.direction != TransferDirection.receiving ||
          s.status != TransferStatus.paused) {
        continue;
      }
      if (ChunkStore.manifestsMatchForResume(s.manifest, incoming, senderId)) {
        return s;
      }
    }
    return null;
  }

  Future<void> _acceptOffer(
    PeerConnection conn,
    FileManifest manifest,
    PeerInfo senderInfo,
  ) async {
    // ── Resume path ────────────────────────────────────────────────────────
    // If a session for this transferId already exists and is paused (i.e. the
    // connection dropped earlier but the user did NOT cancel), OR another paused
    // receiving session matches the exact same file from the same sender
    // (e.g. sender restarted and re-selected the same file), resume silently
    // from existing chunks on disk.
    final matchedPaused = _sessions[manifest.transferId] == null
        ? _findMatchingPausedReceivingSession(manifest, senderInfo.deviceId)
        : null;
    if (matchedPaused != null) {
      final oldId = matchedPaused.manifest.transferId;
      _sessions.remove(oldId);
      _inFlight.remove(oldId);
      _writingChunks.remove(oldId);
      _inFlightSources.remove(oldId);
      _requestTimes.remove(oldId);
      _swarms.remove(oldId);

      final migrated = TransferSession(
        manifest: manifest,
        direction: TransferDirection.receiving,
        savePath: matchedPaused.savePath,
        haveBitset: Uint8List.fromList(matchedPaused.haveBitset),
        status: TransferStatus.transferring,
      )..recalculateBytesTransferred();
      _sessions[manifest.transferId] = migrated;

      matchedPaused.status = TransferStatus.cancelled;
      _emit(matchedPaused, force: true);

      final store = await ChunkStore.open(
        manifest,
        migrated.savePath,
        preserveBitset: migrated.haveBitset,
      );
      _stores[manifest.transferId] = store;

      final swarm = SwarmCoordinator(manifest.transferId);
      _swarms[manifest.transferId] = swarm;
      swarm.addPeer(senderInfo, conn,
          isSeed: true, chunkCount: manifest.chunkCount, sendPeerList: false);
      _connRemoteId[conn] = senderInfo.deviceId;

      conn.sendJson({
        'type': MsgType.offerAccept,
        'transferId': manifest.transferId,
        'deviceId': deviceId,
        'tcpPort': server.port,
        if (advertisedFastPort > 0) 'fastPort': advertisedFastPort,
        'have': store.haveIndices,
      });

      if (store.isComplete) {
        await store.finalize();
        migrated.status = TransferStatus.completed;
        _maybeStopPumpTimer();
        _emit(migrated, force: true);
        _refreshTurnState(senderInfo.deviceId);
        return;
      }

      _startPumpTimer();
      _emit(migrated, force: true);
      _refreshTurnState(senderInfo.deviceId);
      _pump(manifest.transferId);
      return;
    }

    final existingSession = _sessions[manifest.transferId];
    if (existingSession != null &&
        existingSession.status == TransferStatus.paused) {
      existingSession.userPaused = false;
      existingSession.status = TransferStatus.transferring;
      // Re-open the ChunkStore from the .tmp + .swarmdrop on disk.
      final store =
          await _ensureChunkStoreOpen(manifest.transferId, existingSession);
      if (store == null ||
          existingSession.status != TransferStatus.transferring) {
        return;
      }

      // Restore swarm with the reconnected sender as seed.
      final swarm = SwarmCoordinator(manifest.transferId);
      _swarms[manifest.transferId] = swarm;
      swarm.addPeer(senderInfo, conn,
          isSeed: true, chunkCount: manifest.chunkCount, sendPeerList: false);
      _connRemoteId[conn] = senderInfo.deviceId;

      // Re-sync our have-bitset with the sender so it knows what to skip.
      conn.sendJson({
        'type': MsgType.offerAccept,
        'transferId': manifest.transferId,
        'deviceId': deviceId,
        'tcpPort': server.port,
        if (advertisedFastPort > 0) 'fastPort': advertisedFastPort,
        'have': store.haveIndices,
      });

      if (store.isComplete) {
        await store.finalize();
        existingSession.status = TransferStatus.completed;
        _maybeStopPumpTimer();
        _emit(existingSession, force: true);
        _refreshTurnState(senderInfo.deviceId);
        return;
      }

      existingSession.userPaused = false;
      existingSession.status = TransferStatus.transferring;
      _emit(existingSession, force: true);

      _startPumpTimer();
      _refreshTurnState(senderInfo.deviceId);
      _pump(manifest.transferId);
      return;
    }

    // ── Fresh-offer path (with on-disk partial match resume) ──────────────
    final diskMatch = await ChunkStore.findMatchingIncomplete(
      Directory(defaultSaveDir),
      manifest,
      senderInfo.deviceId,
    );

    final chosenPath = await onIncomingOffer(manifest, senderInfo);
    if (chosenPath == null) {
      conn.sendJson({
        'type': MsgType.offerReject,
        'transferId': manifest.transferId,
        'deviceId': deviceId,
      });
      return;
    }

    final targetPath = diskMatch?.savePath ?? chosenPath;
    final store = await ChunkStore.open(
      manifest,
      targetPath,
      preserveBitset: diskMatch?.haveBitset,
    );
    _stores[manifest.transferId] = store;

    final session = TransferSession(
      manifest: manifest,
      direction: TransferDirection.receiving,
      savePath: targetPath,
      haveBitset: store.haveBitset,
      status: TransferStatus.transferring,
    );
    session.recalculateBytesTransferred();
    _sessions[manifest.transferId] = session;

    final swarm = SwarmCoordinator(manifest.transferId);
    _swarms[manifest.transferId] = swarm;
    // Mark sender as seed node holding all chunks
    swarm.addPeer(senderInfo, conn,
        isSeed: true, chunkCount: manifest.chunkCount, sendPeerList: false);
    _connRemoteId[conn] = senderInfo.deviceId;

    conn.sendJson({
      'type': MsgType.offerAccept,
      'transferId': manifest.transferId,
      'deviceId': deviceId,
      'tcpPort': server.port,
      if (advertisedFastPort > 0) 'fastPort': advertisedFastPort,
      'have': store.haveIndices,
    });

    if (store.isComplete) {
      // Handles 0-byte files immediately.
      await store.finalize();
      session.status = TransferStatus.completed;
      _maybeStopPumpTimer();
      _emit(session, force: true);
      _refreshTurnState(senderInfo.deviceId);
      return;
    }

    if (_remotelyPausedOfferIds.remove(manifest.transferId)) {
      session.userPaused = true;
      session.status = TransferStatus.paused;
      _stores.remove(manifest.transferId);
      await store.suspend();
      _emit(session, force: true);
      _refreshTurnState(senderInfo.deviceId);
      return;
    }

    // Start the periodic pump timer if not already running.
    _startPumpTimer();

    _emit(session);
    _refreshTurnState(senderInfo.deviceId);
    _pump(manifest.transferId);
  }

  void _startPumpTimer() {
    _pumpTimer ??= Timer.periodic(const Duration(milliseconds: 250), (_) {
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
    final session = _sessions[transferId];
    if (session == null || session.status == TransferStatus.cancelled) return;

    final swarm = _swarms.putIfAbsent(transferId, () {
      final s = SwarmCoordinator(transferId);
      s.recordBitfield(
          deviceId, List.generate(session.manifest.chunkCount, (i) => i));
      return s;
    });
    if (swarm.connectionFor(devId) != conn) {
      String remoteIp = '';
      try {
        remoteIp = conn.socket.remoteAddress.address;
      } catch (_) {}
      swarm.addPeer(
        PeerInfo(
          deviceId: devId,
          deviceName: _connRemoteName[conn] ?? 'Peer',
          platform: DevicePlatform.unknown,
          ip: remoteIp,
          tcpPort: (msg['tcpPort'] as num?)?.toInt() ?? 51821,
          fastPort: (msg['fastPort'] as num?)?.toInt() ?? 0,
          certFingerprint: _knownPeerFingerprints[devId] ?? '',
        ),
        conn,
        sendPeerList: false,
      );
    }
    swarm.recordBitfield(devId, haveSet.toList());
    session.peerHaveMap[devId] = haveSet;
    _updateSenderProgress(transferId);
    _refreshTurnState(devId);

    // Share swarm peer lists now that this receiver has accepted and set up
    // its local SwarmCoordinator.
    swarm.broadcastPeerLists();
  }

  void _onOfferReject(PeerConnection conn, Map<String, dynamic> msg) {
    final transferId = msg['transferId'] as String?;
    if (transferId == null) return;
    final devId = (msg['deviceId'] as String?) ?? _connRemoteId[conn];
    final session = _sessions[transferId];
    if (session == null) return;

    final swarm = _swarms[transferId];
    if (devId != null) {
      swarm?.removePeer(devId);
      session.targetPeerIds.remove(devId);
      session.peerHaveMap.remove(devId);
    } else {
      swarm?.removeConnection(conn);
    }

    // If no targets/peers remain for this outgoing transfer, cancel it locally.
    if (session.direction == TransferDirection.sending &&
        session.targetPeerIds.isEmpty &&
        (swarm == null || swarm.swarmSize == 0) &&
        (_pendingOffers[transferId] ?? 0) == 0) {
      _sessions.remove(transferId);
      _pendingOffers.remove(transferId);
      _inFlight.remove(transferId);
      _writingChunks.remove(transferId);
      _inFlightSources.remove(transferId);
      _requestTimes.remove(transferId);
      _transferSendQueues.remove(transferId);
      unawaited(_closeSourceRaf(transferId));
      _sourceFiles.remove(transferId);
      _sourceReadQueues.remove(transferId);
      _senderSentChunks.remove(transferId);
      _swarms.remove(transferId);
      session.status = TransferStatus.cancelled;
      _emit(session, force: true);
      _refreshAllTurnStates();
    } else {
      _updateSenderProgress(transferId);
      _refreshAllTurnStates();
    }
  }

  // -- gossip: someone in the swarm just finished a chunk ------------------

  void _onHave(PeerConnection conn, Map<String, dynamic> msg) {
    final transferId = msg['transferId'] as String;
    final devId = msg['deviceId'] as String;
    final chunkIdx = msg['chunkIndex'] as int;
    final swarm = _swarms[transferId];
    if (swarm == null) return;
    swarm.recordHaveAndBroadcast(
      devId,
      chunkIdx,
      excludeId: deviceId,
      fromPeerId: _connRemoteId[conn],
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
        final conn = await _connectForData(info);
        _connRemoteId[conn] = info.deviceId;
        _listen(conn);
        conn.sendJson({
          'type': MsgType.hello,
          'deviceId': deviceId,
          'deviceName': deviceName,
          'platform': platform.name,
          'tcpPort': server.port,
          if (advertisedFastPort > 0) 'fastPort': advertisedFastPort,
          'transferId': transferId,
        });
        swarm.addPeer(info, conn, sendPeerList: false);
        final mine = _sessions[transferId];
        if (mine != null) {
          conn.sendJson({
            'type': MsgType.bitfield,
            'transferId': transferId,
            'deviceId': deviceId,
            'have': mine.haveIndices,
          });
          _emit(mine, force: true);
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
    if (session == null ||
        session.status == TransferStatus.cancelled ||
        session.status == TransferStatus.paused) {
      return;
    }
    final manifest = session.manifest;
    if (index < 0 || index >= manifest.chunks.length) return;

    final sendKey = '$transferId:$index';
    final pendingForConn =
        _pendingChunkSends.putIfAbsent(conn, () => <String>{});
    if (!pendingForConn.add(sendKey)) {
      return; // Already queued/sending this chunk on this connection
    }

    // Fire-and-forget: disk read and socket flush are sequentialized per
    // transfer so other concurrent transfers' frames are not starved.
    () async {
      try {
        final bytes = await _readLocalChunk(transferId, manifest, index);
        if (bytes != null) {
          final sent = await _sendChunkToPeer(conn, transferId, index, bytes);
          if (sent) {
            final targetId = _connRemoteId[conn] ?? conn.remoteId;
            if (targetId.isNotEmpty) {
              session.recordChunkSentTo(targetId, bytes.length);
              final targetName = _connRemoteName[conn];
              if (targetName != null && targetName.isNotEmpty) {
                session.peerNames[targetId] = targetName;
              }
            }
            _onChunkSent(transferId, index);
            if (session.direction == TransferDirection.receiving) {
              _emit(session);
            }
          }
        }
      } finally {
        _pendingChunkSends[conn]?.remove(sendKey);
      }
    }();
  }

  // ---------------------------------------------------------------------
  // TIME-DIVISION DUPLEX (TDD) TURN COORDINATION
  // ---------------------------------------------------------------------

  bool _isBidirectionalWith(String peerId) {
    bool hasSending = false;
    bool hasReceiving = false;
    for (final s in _sessions.values) {
      if (s.status != TransferStatus.transferring) continue;
      final tId = s.manifest.transferId;
      if (s.direction == TransferDirection.sending) {
        if (s.peerHaveMap.containsKey(peerId) &&
            (s.targetPeerIds.contains(peerId) ||
                _swarms[tId]?.connectionFor(peerId) != null)) {
          hasSending = true;
        }
      } else {
        if (s.manifest.senderId == peerId ||
            _swarms[tId]?.connectionFor(peerId) != null) {
          hasReceiving = true;
        }
      }
      if (hasSending && hasReceiving) return true;
    }
    return false;
  }

  bool _canPullFrom(String peerId) {
    final state = _turnStates[peerId];
    if (state == null) return true;
    return state.phase == _TurnPhase.pulling;
  }

  bool _hasInFlightFrom(String peerId) {
    for (final entry in _inFlightSources.entries) {
      final tId = entry.key;
      final s = _sessions[tId];
      if (s == null ||
          s.direction != TransferDirection.receiving ||
          s.status != TransferStatus.transferring) {
        continue;
      }
      if (entry.value.values.any((src) => src == peerId)) {
        return true;
      }
    }
    return false;
  }

  void _refreshAllTurnStates() {
    final peerIds = <String>{..._turnStates.keys};
    for (final s in _sessions.values) {
      if (s.status != TransferStatus.transferring) continue;
      if (s.direction == TransferDirection.sending) {
        peerIds.addAll(s.targetPeerIds);
        peerIds.addAll(s.peerHaveMap.keys);
      } else if (s.manifest.senderId.isNotEmpty) {
        peerIds.add(s.manifest.senderId);
      }
    }
    for (final id in peerIds) {
      if (id.isNotEmpty && id != deviceId) {
        _refreshTurnState(id);
      }
    }
  }

  void _refreshTurnState(String peerId) {
    if (peerId.isEmpty || peerId == deviceId) return;
    if (!_isBidirectionalWith(peerId)) {
      final prev = _turnStates.remove(peerId);
      if (prev != null) {
        final heldTurn = prev.phase == _TurnPhase.pulling ||
            prev.phase == _TurnPhase.draining;
        prev.cancelTimers();
        if (heldTurn) {
          _sendTurnYield(peerId);
        }
        _pumpReceivingFrom(peerId);
      }
      _syncSessionTurnStates();
      return;
    }

    if (_turnStates.containsKey(peerId)) {
      _syncSessionTurnStates();
      return;
    }

    // Deterministic initial turn holder avoids both devices starting at once.
    final startPulling = deviceId.compareTo(peerId) < 0;
    if (startPulling) {
      _startPullingTurn(peerId);
    } else {
      _enterYieldingTurn(peerId);
    }
  }

  void _syncSessionTurnStates() {
    for (final s in List.of(_sessions.values)) {
      TurnSharingState next = TurnSharingState.none;
      if (s.status == TransferStatus.transferring) {
        if (s.direction == TransferDirection.receiving) {
          final st = _turnStates[s.manifest.senderId];
          if (st != null) {
            next = st.phase == _TurnPhase.pulling
                ? TurnSharingState.activeTurn
                : TurnSharingState.waitingTurn;
          }
        } else {
          for (final pid in {...s.targetPeerIds, ...s.peerHaveMap.keys}) {
            if (pid == deviceId) continue;
            final st = _turnStates[pid];
            if (st != null) {
              next = (st.phase == _TurnPhase.yielding ||
                      st.phase == _TurnPhase.draining)
                  ? TurnSharingState.activeTurn
                  : TurnSharingState.waitingTurn;
              if (next == TurnSharingState.activeTurn) break;
            }
          }
        }
      }
      if (s.turnState != next) {
        s.turnState = next;
        _emit(s, force: true);
      }
    }
  }

  void _startPullingTurn(String peerId) {
    if (!_isBidirectionalWith(peerId)) {
      _refreshTurnState(peerId);
      return;
    }
    final state = _turnStates.putIfAbsent(
        peerId, () => _PeerTurnState(_TurnPhase.pulling));
    state.cancelTimers();
    state.phase = _TurnPhase.pulling;
    state.turnTimer = Timer(bidirectionalTurnDuration, () {
      _beginDrainTurn(peerId);
    });
    _syncSessionTurnStates();
    _pumpReceivingFrom(peerId);
  }

  void _beginDrainTurn(String peerId) {
    final state = _turnStates[peerId];
    if (state == null) return;
    if (!_isBidirectionalWith(peerId)) {
      _refreshTurnState(peerId);
      return;
    }
    state.turnTimer = null;
    state.phase = _TurnPhase.draining;
    if (!_hasInFlightFrom(peerId)) {
      _finishDrainAndYield(peerId);
      return;
    }
    state.drainTimer?.cancel();
    state.drainTimer = Timer(const Duration(milliseconds: 700), () {
      _finishDrainAndYield(peerId);
    });
  }

  void _finishDrainAndYield(String peerId) {
    final state = _turnStates[peerId];
    if (state == null) return;
    state.drainTimer?.cancel();
    state.drainTimer = null;
    if (!_isBidirectionalWith(peerId)) {
      _refreshTurnState(peerId);
      return;
    }
    _enterYieldingTurn(peerId);
    _sendTurnYield(peerId);
  }

  void _enterYieldingTurn(String peerId) {
    final state = _turnStates.putIfAbsent(
        peerId, () => _PeerTurnState(_TurnPhase.yielding));
    state.cancelTimers();
    state.phase = _TurnPhase.yielding;
    state.watchdogTimer = Timer(
      bidirectionalTurnDuration + const Duration(milliseconds: 1800),
      () => _onWatchdog(peerId),
    );
    _syncSessionTurnStates();
  }

  void _onTurnYield(String peerId) {
    if (!_isBidirectionalWith(peerId)) {
      _refreshTurnState(peerId);
      return;
    }
    final state = _turnStates[peerId];
    if (state == null || state.phase == _TurnPhase.yielding) {
      _startPullingTurn(peerId);
    }
  }

  void _onWatchdog(String peerId) {
    final state = _turnStates[peerId];
    if (state == null || state.phase != _TurnPhase.yielding) return;
    if (!_isBidirectionalWith(peerId)) {
      _refreshTurnState(peerId);
      return;
    }
    _startPullingTurn(peerId);
  }

  void _sendTurnYield(String peerId) {
    PeerConnection? conn;
    for (final s in _swarms.values) {
      conn = s.connectionFor(peerId);
      if (conn != null) break;
    }
    if (conn == null) {
      for (final entry in _connRemoteId.entries) {
        if (entry.value == peerId) {
          conn = entry.key;
          break;
        }
      }
    }
    conn?.sendJson({
      'type': MsgType.turnYield,
      'deviceId': deviceId,
    });
  }

  void _pumpReceivingFrom(String peerId) {
    for (final s in List.of(_sessions.values)) {
      if (s.direction != TransferDirection.receiving ||
          s.status != TransferStatus.transferring) {
        continue;
      }
      final tId = s.manifest.transferId;
      if (s.manifest.senderId == peerId ||
          _swarms[tId]?.connectionFor(peerId) != null) {
        _pump(tId);
      }
    }
  }

  void _onChunkSent(String transferId, int chunkIndex) {
    final session = _sessions[transferId];
    if (session == null || session.direction != TransferDirection.sending) {
      return;
    }
    final sent = _senderSentChunks.putIfAbsent(transferId, () => <int>{});
    sent.add(chunkIndex);

    int sentBytes = 0;
    for (final idx in sent) {
      if (idx < session.manifest.chunks.length) {
        sentBytes += session.manifest.chunks[idx].length;
      }
    }

    if (sentBytes > session.bytesTransferred) {
      session.bytesTransferred = sentBytes;
      _emit(session);
    }
  }

  Future<bool> _sendChunkToPeer(
      PeerConnection conn, String transferId, int index, List<int> bytes) async {
    // Keyed by transferId (not PeerConnection) so chunk sends for transfer
    // A→B are serialized against each other but do NOT block the independent
    // transfer B→A from making progress on its own queue.
    final prev = _transferSendQueues[transferId] ?? Future.value();
    final completer = Completer<void>();
    _transferSendQueues[transferId] = completer.future;

    try {
      await prev;
    } catch (_) {}

    try {
      final useImmediateFlush = _turnStates.isNotEmpty;
      final ok = useImmediateFlush
          ? await conn.sendChunkFlushed(transferId, index, bytes)
          : await conn.sendChunkPipelined(transferId, index, bytes);
      if (useImmediateFlush) {
        await Future<void>.delayed(Duration.zero);
      }
      return ok;
    } finally {
      completer.complete();
    }
  }

  Future<void> _ensureSourceRafOpen(String transferId) async {
    final source = _sourceFiles[transferId];
    if (source == null) return;
    final prev = _sourceReadQueues[transferId] ?? Future.value();
    final completer = Completer<void>();
    _sourceReadQueues[transferId] = completer.future;

    try {
      await prev;
    } catch (_) {}

    try {
      final session = _sessions[transferId];
      if (session == null ||
          session.status == TransferStatus.paused ||
          session.status == TransferStatus.cancelled ||
          session.status == TransferStatus.completed) {
        return;
      }
      if (!_sourceRafs.containsKey(transferId)) {
        _sourceRafs[transferId] = await source.open();
      }
    } catch (_) {
    } finally {
      completer.complete();
    }
  }

  Future<ChunkStore?> _ensureChunkStoreOpen(
      String transferId, TransferSession session) async {
    final existing = _stores[transferId];
    if (existing != null) return existing;
    if (session.savePath.isEmpty) return null;

    final inFlight = _storeOpenFutures[transferId];
    if (inFlight != null) {
      return await inFlight;
    }

    final future = () async {
      final opened = await ChunkStore.open(session.manifest, session.savePath);
      if (session.status == TransferStatus.paused ||
          session.status == TransferStatus.cancelled ||
          session.status == TransferStatus.completed) {
        await opened.suspend();
        return null;
      }
      _stores[transferId] = opened;
      int bytes = 0;
      for (int i = 0;
          i < session.haveBitset.length && i < opened.haveBitset.length;
          i++) {
        session.haveBitset[i] = opened.haveBitset[i];
        if (opened.haveBitset[i] == 1) {
          bytes += session.manifest.chunks[i].length;
        }
      }
      session.bytesTransferred = bytes;
      return opened;
    }();

    _storeOpenFutures[transferId] = future;
    try {
      return await future;
    } finally {
      if (identical(_storeOpenFutures[transferId], future)) {
        _storeOpenFutures.remove(transferId);
      }
    }
  }

  Future<void> _closeSourceRaf(String transferId) async {
    final prev = _sourceReadQueues[transferId] ?? Future.value();
    final completer = Completer<void>();
    _sourceReadQueues[transferId] = completer.future;

    try {
      await prev;
    } catch (_) {}

    try {
      final raf = _sourceRafs.remove(transferId);
      if (raf != null) {
        await raf.close();
      }
    } catch (_) {
    } finally {
      completer.complete();
    }
  }

  Future<List<int>?> _readLocalChunk(
      String transferId, FileManifest manifest, int index) async {
    final source = _sourceFiles[transferId];
    if (source != null) {
      // Sequentialize reads using cached open RAF to eliminate kernel open/close syscall overhead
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
        session.status == TransferStatus.paused ||
        session.status == TransferStatus.completed) {
      return;
    }
    if (payload.chunkIndex < 0 ||
        payload.chunkIndex >= session.manifest.chunks.length) {
      return;
    }
    final writing =
        _writingChunks.putIfAbsent(payload.transferId, () => <int>{});
    if (session.hasChunk(payload.chunkIndex) ||
        writing.contains(payload.chunkIndex)) {
      _inFlight[payload.transferId]?.remove(payload.chunkIndex);
      _inFlightSources[payload.transferId]?.remove(payload.chunkIndex);
      _requestTimes[payload.transferId]?.remove(payload.chunkIndex);
      return;
    }

    final chunk = session.manifest.chunks[payload.chunkIndex];
    final valid = await FileChunker.verifyChunk(payload.bytes, chunk);
    final srcId = _inFlightSources[payload.transferId]?.remove(payload.chunkIndex);
    _inFlight[payload.transferId]?.remove(payload.chunkIndex);
    _requestTimes[payload.transferId]?.remove(payload.chunkIndex);

    if (srcId != null &&
        _turnStates[srcId]?.phase == _TurnPhase.draining &&
        !_hasInFlightFrom(srcId)) {
      _finishDrainAndYield(srcId);
    }

    if (session.status == TransferStatus.paused ||
        session.status == TransferStatus.cancelled ||
        session.status == TransferStatus.completed ||
        !identical(_stores[payload.transferId], store)) {
      return;
    }

    if (!valid) {
      _pump(payload.transferId); // corrupt/mismatched — re-request elsewhere
      return;
    }

    // Track as writing and immediately request the next chunk so disk writes
    // overlap with network transit (eliminating stop-and-wait disk stalls).
    writing.add(payload.chunkIndex);
    if (writing.length <= 4) {
      _pump(payload.transferId);
    }

    final ok = await store.writeChunk(payload.chunkIndex, payload.bytes,
        skipVerify: true);
    _writingChunks[payload.transferId]?.remove(payload.chunkIndex);

    if (!ok) {
      if (identical(_stores[payload.transferId], store) &&
          session.status == TransferStatus.transferring) {
        _pump(payload.transferId);
      }
      return;
    }

    session.markHave(payload.chunkIndex);
    if (srcId != null && srcId.isNotEmpty) {
      session.recordChunkReceivedFrom(
          payload.chunkIndex, srcId, payload.bytes.length);
    }
    if (!identical(_stores[payload.transferId], store) ||
        session.status == TransferStatus.cancelled) {
      return;
    }
    _swarms[payload.transferId]
        ?.recordHaveAndBroadcast(deviceId, payload.chunkIndex);

    if (store.isComplete) {
      if (session.status != TransferStatus.completed) {
        session.status = TransferStatus.completed;
        await store.finalize();
        // Stop the pump timer if no more active receiving sessions remain.
        _maybeStopPumpTimer();
        _emit(session, force: true);
        _refreshAllTurnStates();
      }
    } else {
      _emit(session, force: session.completedChunkCount == 1);
      _pump(payload.transferId);
    }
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
    final inFlightSources =
        _inFlightSources.putIfAbsent(transferId, () => <int, String>{});
    final reqTimes =
        _requestTimes.putIfAbsent(transferId, () => <int, DateTime>{});

    // 1. Purge any in-flight chunks that have already been confirmed/received
    inFlight.removeWhere((index) {
      if (session.hasChunk(index)) {
        reqTimes.remove(index);
        inFlightSources.remove(index);
        return true;
      }
      return false;
    });

    // 2. Purge chunks assigned to peers that disconnected, and only timeout
    // requests when the connection is actually silent (no bytes received in
    // the last 5s) so slower bidirectional Wi-Fi streams don't trigger
    // duplicate re-request storms while actively downloading a 2 MB chunk.
    final now = DateTime.now();
    inFlight.removeWhere((index) {
      final srcId = inFlightSources[index];
      final srcConn = srcId != null ? swarm.connectionFor(srcId) : null;
      if (srcId != null && srcConn == null) {
        reqTimes.remove(index);
        inFlightSources.remove(index);
        return true;
      }
      final reqTime = reqTimes[index];
      final socketSilent =
          srcConn == null || now.difference(srcConn.lastReceivedAt).inSeconds >= 5;
      if (reqTime != null &&
          now.difference(reqTime).inSeconds >= 12 &&
          socketSilent) {
        reqTimes.remove(index);
        inFlightSources.remove(index);
        return true;
      }
      return false;
    });

    final writing = _writingChunks[transferId] ?? const <int>{};
    final missing = session.missingChunks
        .where((i) => !inFlight.contains(i) && !writing.contains(i));
    final activeCount = _sessions.values
        .where((s) => s.status == TransferStatus.transferring)
        .length;
    final isMultiTransfer = activeCount > 1;
    final windowSize = _getRequestWindow(
        session.manifest.fileSize, session.manifest.chunkSize,
        isMultiTransfer: isMultiTransfer);

    bool dispatched = false;
    for (final index in missing) {
      if (inFlight.length >= windowSize) {
        break;
      }
      final sourceId = swarm.bestSourceFor(index, excludeId: deviceId);
      if (sourceId == null || !_canPullFrom(sourceId)) {
        continue;
      }
      final conn = swarm.connectionFor(sourceId);
      if (conn == null) {
        continue;
      }

      inFlight.add(index);
      inFlightSources[index] = sourceId;
      reqTimes[index] = now;
      conn.sendJson({
        'type': MsgType.requestChunk,
        'transferId': transferId,
        'chunkIndex': index,
      });
      dispatched = true;
    }
    if (dispatched) {
      _emit(session);
    }
  }

  void _updateSenderProgress(String transferId) {
    final session = _sessions[transferId];
    if (session == null || session.direction != TransferDirection.sending) {
      return;
    }

    int peerBytesFor(String peerId) {
      final haveChunks = session.peerHaveMap[peerId] ?? const <int>{};
      int bytes = 0;
      for (final chunkIdx in haveChunks) {
        if (chunkIdx < session.manifest.chunks.length) {
          bytes += session.manifest.chunks[chunkIdx].length;
        }
      }
      return bytes;
    }

    int maxPeerBytes = 0;
    for (final peerId in session.peerHaveMap.keys) {
      if (peerId == deviceId) continue;
      final b = peerBytesFor(peerId);
      if (b > maxPeerBytes) maxPeerBytes = b;
    }

    int sentBytes = 0;
    final sent = _senderSentChunks[transferId];
    if (sent != null) {
      for (final idx in sent) {
        if (idx < session.manifest.chunks.length) {
          sentBytes += session.manifest.chunks[idx].length;
        }
      }
    }

    final bestBytes = maxPeerBytes > sentBytes ? maxPeerBytes : sentBytes;
    if (bestBytes > session.bytesTransferred) {
      session.bytesTransferred = bestBytes;
    }

    final targets = session.targetPeerIds;
    final allTargetsComplete = targets.isNotEmpty
        ? targets.every((id) => peerBytesFor(id) >= session.manifest.fileSize)
        : (maxPeerBytes >= session.manifest.fileSize &&
            session.peerHaveMap.keys.any((id) => id != deviceId));

    if (allTargetsComplete && session.status != TransferStatus.completed) {
      session.status = TransferStatus.completed;
      unawaited(_closeSourceRaf(transferId));
      _emit(session);
      _refreshAllTurnStates();
      return;
    }
    _emit(session);
  }

  Set<PeerConnection> _connectionsForSessionPeers(
      String transferId, TransferSession session) {
    final byPeerId = <String, PeerConnection>{};
    final unmapped = <PeerConnection>{};
    final swarm = _swarms[transferId];
    if (swarm != null) {
      for (final conn in swarm.allConnections) {
        if (conn.isClosed) continue;
        final pid = _connRemoteId[conn] ?? conn.remoteId;
        if (pid.isNotEmpty) {
          byPeerId.putIfAbsent(pid, () => conn);
        } else {
          unmapped.add(conn);
        }
      }
    }
    final peerIds = {
      ...session.targetPeerIds,
      if (session.manifest.senderId.isNotEmpty) session.manifest.senderId,
    }..remove(deviceId);
    for (final entry in _connRemoteId.entries) {
      final conn = entry.key;
      final pid = entry.value;
      if (!conn.isClosed && peerIds.contains(pid)) {
        byPeerId.putIfAbsent(pid, () => conn);
      }
    }
    return {...byPeerId.values, ...unmapped};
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
    _writingChunks.remove(transferId);
    _inFlightSources.remove(transferId);
    _requestTimes.remove(transferId);

    // Broadcast pause to ALL connected swarm peers and any live peer channels
    for (final conn in _connectionsForSessionPeers(transferId, session)) {
      conn.sendJson({
        'type': MsgType.pause,
        'transferId': transferId,
        'deviceId': deviceId,
      });
    }

    if (session.direction == TransferDirection.receiving) {
      final store = _stores.remove(transferId);
      store?.suspend(); // persist bitset
    } else {
      unawaited(_closeSourceRaf(transferId));
    }

    _maybeStopPumpTimer();
    _emit(session, force: true);
    _refreshAllTurnStates();
  }

  /// Resumes a paused/failed transfer and returns true if at least one live
  /// connection accepted the resume control frame (false if callers need to
  /// reconnect to peers first).
  Future<bool> resumeTransfer(String transferId) async {
    final session = _sessions[transferId];
    if (session == null) {
      return false;
    }
    if (session.status != TransferStatus.paused &&
        session.status != TransferStatus.failed) {
      return false;
    }

    session.userPaused = false;
    session.status = TransferStatus.transferring;
    _emit(session, force: true);

    if (session.direction == TransferDirection.sending) {
      // Re-open source RAF serialized against any pending _closeSourceRaf
      await _ensureSourceRafOpen(transferId);
      if (session.status != TransferStatus.transferring) {
        return false;
      }
      int sentCount = 0;
      for (final conn in _connectionsForSessionPeers(transferId, session)) {
        final ok = await conn.sendJsonFlushed({
          'type': MsgType.resume,
          'transferId': transferId,
          'deviceId': deviceId,
          'tcpPort': server.port,
        });
        if (ok) {
          sentCount++;
        } else {
          _swarms[transferId]?.removeConnection(conn);
          unawaited(conn.close());
        }
      }
      _refreshAllTurnStates();
      return sentCount > 0;
    } else {
      // Receiving role: re-open ChunkStore if needed
      final store = await _ensureChunkStoreOpen(transferId, session);
      if (session.status != TransferStatus.transferring) {
        return false;
      }

      int sentCount = 0;
      for (final conn in _connectionsForSessionPeers(transferId, session)) {
        final ok = await conn.sendJsonFlushed({
          'type': MsgType.resume,
          'transferId': transferId,
          'deviceId': deviceId,
          'tcpPort': server.port,
          'have': store?.haveIndices ?? session.haveIndices,
        });
        if (ok) {
          sentCount++;
        } else {
          _swarms[transferId]?.removeConnection(conn);
          unawaited(conn.close());
        }
      }

      _startPumpTimer();
      _refreshAllTurnStates();
      _pump(transferId);
      return sentCount > 0;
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
      final conn = await _connectForData(senderPeer);
      _connRemoteId[conn] = senderPeer.deviceId;
      _listen(conn);

      final store = await _ensureChunkStoreOpen(transferId, session);

      conn.sendJson({
        'type': MsgType.hello,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform.name,
        'tcpPort': server.port,
        if (advertisedFastPort > 0) 'fastPort': advertisedFastPort,
        'transferId': transferId,
      });

      conn.sendJson({
        'type': MsgType.offerAccept,
        'transferId': transferId,
        'deviceId': deviceId,
        'tcpPort': server.port,
        if (advertisedFastPort > 0) 'fastPort': advertisedFastPort,
        'have': store?.haveIndices ?? session.haveIndices,
      });

      swarm.addPeer(senderPeer, conn,
          isSeed: true,
          chunkCount: session.manifest.chunkCount,
          sendPeerList: false);
    } catch (_) {}
  }

  /// Restores an interrupted (paused) transfer session loaded from disk after
  /// an app restart so the user can resume or cancel it cleanly.
  void restorePausedSession(TransferSession session, {File? sourceFile}) {
    final tId = session.manifest.transferId;
    if (_sessions.containsKey(tId)) return;
    session.status = TransferStatus.paused;
    _sessions[tId] = session;
    if (sourceFile != null) {
      _sourceFiles[tId] = sourceFile;
    }
    _emit(session, force: true);
  }

  /// Removes a completed or failed session locally without sending
  /// [MsgType.cancel] to remote peers.
  void dismissTransfer(String transferId) {
    final session = _sessions.remove(transferId);
    if (session == null) return;
    _pendingOffers.remove(transferId);
    _inFlight.remove(transferId);
    _writingChunks.remove(transferId);
    _inFlightSources.remove(transferId);
    _requestTimes.remove(transferId);
    _transferSendQueues.remove(transferId);
    _stores.remove(transferId)?.suspend();
    unawaited(_closeSourceRaf(transferId));
    _sourceFiles.remove(transferId);
    _sourceReadQueues.remove(transferId);
    _senderSentChunks.remove(transferId);
    _swarms.remove(transferId);
    _lastEmitTimes.remove(transferId);
    _maybeStopPumpTimer();
    _refreshAllTurnStates();
  }

  void cancelTransfer(String transferId, {bool deletePartialFiles = true}) {
    final session = _sessions[transferId];
    if (session == null) return;

    session.status = TransferStatus.cancelled;
    _emit(session);

    // Broadcast cancel to ALL connected swarm peers and any live connections to counterpart peers
    final swarm = _swarms[transferId];
    final connsToSend = <PeerConnection>{};
    if (swarm != null) {
      connsToSend.addAll(swarm.allConnections);
    }
    final targetIds = {...session.targetPeerIds, session.manifest.senderId};
    for (final entry in _connRemoteId.entries) {
      if (targetIds.contains(entry.value)) {
        connsToSend.add(entry.key);
      }
    }

    for (final conn in connsToSend) {
      try {
        conn.sendJson({
          'type': MsgType.cancel,
          'transferId': transferId,
          'keepPartial': !deletePartialFiles,
        });
      } catch (_) {}
    }

    _pendingOffers.remove(transferId);
    _inFlight.remove(transferId);
    _writingChunks.remove(transferId);
    _inFlightSources.remove(transferId);
    _requestTimes.remove(transferId);
    _transferSendQueues.remove(transferId);

    final store = _stores.remove(transferId);
    if (store != null) {
      if (deletePartialFiles) {
        store.close();
      } else {
        // Keep .tmp and .swarmdrop on disk so re-sending the same file resumes
        // from already-received chunks instead of restarting from 0%.
        store.suspend();
      }
    } else if (deletePartialFiles &&
        session.direction == TransferDirection.receiving &&
        session.savePath.isNotEmpty) {
      ChunkStore.deleteOrphanedFiles(session.savePath);
    }

    unawaited(_closeSourceRaf(transferId));
    _sourceFiles.remove(transferId);
    _sourceReadQueues.remove(transferId);
    _senderSentChunks.remove(transferId);
    _swarms.remove(transferId);
    _sessions.remove(transferId);

    _maybeStopPumpTimer();
    _refreshAllTurnStates();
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
    if (_updates.isClosed) return;
    final now = DateTime.now();
    final tId = session.manifest.transferId;
    final swarm = _swarms[tId];
    session.swarmPeerCount = swarm?.swarmSize ?? 0;
    session.peerNames[deviceId] = deviceName;
    session.connectedSwarmPeerIds
      ..clear()
      ..addAll(swarm?.connectedPeerIds ?? const <String>[]);
    if (swarm != null) {
      for (final info in swarm.peerInfos) {
        if (info.deviceName.isNotEmpty) {
          session.peerNames[info.deviceId] = info.deviceName;
        }
      }
      for (final conn in swarm.allConnections) {
        final pid = _connRemoteId[conn] ?? conn.remoteId;
        final pname = _connRemoteName[conn];
        if (pid.isNotEmpty && pname != null && pname.isNotEmpty) {
          session.peerNames[pid] = pname;
        }
      }
    }
    session.inFlightChunkSources.clear();
    final activeInFlight = _inFlightSources[tId];
    if (activeInFlight != null &&
        session.status == TransferStatus.transferring) {
      session.inFlightChunkSources.addAll(activeInFlight);
    }
    if (session.status == TransferStatus.transferring) {
      session.updateSpeedSample(now);
    } else if (session.status == TransferStatus.paused ||
        session.status == TransferStatus.completed ||
        session.status == TransferStatus.cancelled ||
        session.status == TransferStatus.failed) {
      session.resetMetrics();
    }
    final lastTime = _lastEmitTimes[tId];

    if (force ||
        session.status == TransferStatus.completed ||
        session.status == TransferStatus.cancelled ||
        session.status == TransferStatus.failed ||
        lastTime == null ||
        now.difference(lastTime).inMilliseconds >= 250) {
      _lastEmitTimes[tId] = now;
      if (!_updates.isClosed) {
        _updates.add(session);
      }
    }
  }

  /// Sends a short UTF-8 text or URL snippet to [targets] over live TCP
  /// connections (connecting directly if no socket is currently open).
  Future<bool> sendTextSnippet(
    String text,
    List<PeerInfo> targets, {
    String? snippetId,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || targets.isEmpty) return false;
    if (utf8.encode(trimmed).length > kMaxSnippetBytes) {
      throw ArgumentError('Text snippet exceeds ${kMaxSnippetBytes ~/ 1024} KB limit');
    }

    int sentCount = 0;
    final id = snippetId ?? DateTime.now().microsecondsSinceEpoch.toString();
    final payload = {
      'type': MsgType.textSnippet,
      'snippetId': id,
      'senderId': deviceId,
      'senderName': deviceName,
      'text': trimmed,
    };

    for (final target in targets) {
      PeerConnection? conn;
      for (final entry in _connRemoteId.entries) {
        if (entry.value == target.deviceId && !entry.key.isClosed) {
          conn = entry.key;
          break;
        }
      }
      if (conn == null) {
        try {
          conn = await connectToPeer(target);
          _connRemoteName[conn] = target.deviceName;
          final helloOk = await conn.sendJsonFlushed({
            'type': MsgType.hello,
            'deviceId': deviceId,
            'deviceName': deviceName,
            'platform': platform.name,
            'tcpPort': server.port,
          });
          if (!helloOk) {
            await conn.close();
            conn = null;
          }
        } catch (_) {
          conn = null;
        }
      }
      if (conn != null) {
        final ok = await conn.sendJsonFlushed(payload);
        if (ok) sentCount++;
      }
    }
    return sentCount > 0;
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

  bool hasSwarmConnections(String transferId) =>
      (_swarms[transferId]?.swarmSize ?? 0) > 0;

  TransferSession? sessionFor(String transferId) => _sessions[transferId];

  Future<void> dispose() async {
    _pumpTimer?.cancel();
    _pumpTimer = null;

    // Synchronously snapshot & clear active sessions/connections first so an
    // abrupt dispose stops serving new/queued chunks immediately.
    final storesToSuspend = List<ChunkStore>.of(_stores.values);
    _stores.clear();
    final rafsToClose = List<RandomAccessFile>.of(_sourceRafs.values);
    _sourceRafs.clear();
    final connsToClose = List<PeerConnection>.of(_connRemoteId.keys);
    _connRemoteId.clear();
    _connRemoteName.clear();
    final swarmsToDispose = List<SwarmCoordinator>.of(_swarms.values);
    _swarms.clear();

    _sessions.clear();
    _sourceFiles.clear();
    _sourceReadQueues.clear();
    _transferSendQueues.clear();
    _senderSentChunks.clear();
    _pendingOffers.clear();
    _pendingPairRequests.clear();
    for (final state in _turnStates.values) {
      state.cancelTimers();
    }
    _turnStates.clear();
    _inFlight.clear();
    _writingChunks.clear();
    _inFlightSources.clear();
    _pendingChunkSends.clear();

    for (final conn in connsToClose) {
      conn.destroy();
    }
    for (final s in swarmsToDispose) {
      s.dispose();
    }
    await _serverSub?.cancel();
    _serverSub = null;
    for (final store in storesToSuspend) {
      try {
        await store.suspend();
      } catch (_) {}
    }
    for (final raf in rafsToClose) {
      try {
        await raf.close();
      } catch (_) {}
    }
    await server.stop();
    if (!_updates.isClosed) {
      await _updates.close();
    }
  }
}
