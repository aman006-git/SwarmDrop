import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../core/models/file_manifest.dart';
import '../core/models/peer_info.dart';
import '../core/models/transfer_session.dart';
import '../core/network/discovery_service.dart';
import '../core/network/peer_connection.dart';
import '../core/network/protocol.dart';
import '../core/transfer/transfer_engine.dart';
import '../ui/widgets/peer_tile.dart';

const _uuid = Uuid();

/// Single source of truth for the UI: identity, discovered peers, and the
/// live set of transfer sessions (both directions). Everything here is
/// plain ChangeNotifier so the test UI can stay simple Provider/Consumer
/// widgets — swap this layer out later for whatever the Figma-driven UI
/// needs without touching the network/transfer core above it.
class TransferService extends ChangeNotifier with WidgetsBindingObserver {
  late final String deviceId;
  late final String deviceName;
  late final DevicePlatform platform;

  DiscoveryService? _discovery;
  TransferEngine? _engine;

  List<PeerInfo> peers = [];
  final Map<String, TransferSession> sessions = {};

  /// Dedicated notifier for session progress — updated on every chunk so only
  /// transfer cards rebuild, NOT the entire HomeScreen (peer list, mode bar…).
  final sessionNotifier = ValueNotifier<List<TransferSession>>([]);

  bool receiveModeEnabled = true;
  final Set<String> allowedReceivePeerIds = {};
  Future<bool> Function(FileManifest manifest, PeerInfo from)?
      onIncomingOfferPrompt;
  void Function(String transferId)? onOfferCancelledPrompt;
  Future<bool> Function(PeerInfo requester)? onIncomingPairRequestPrompt;
  void Function(String requesterDeviceId)? onPairRequestCancelledPrompt;

  /// Active TCP connections to paired peers.
  final Map<String, PeerConnection> activePeerConnections = {};

  /// Peers that have been verified/paired via a TCP handshake.
  final Map<String, PeerConnectionState> peerConnectionStatus = {};

  bool _ready = false;
  bool get isReady => _ready;

  /// Track which paused sender transfers are currently being auto-resumed
  /// to avoid launching duplicate reconnection attempts.
  final Set<String> _resumingTransferIds = {};

  Future<void> initialize() async {
    WidgetsBinding.instance.addObserver(this);
    deviceId = _uuid.v4();
    deviceName = _guessDeviceName();
    platform = Platform.isWindows
        ? DevicePlatform.windows
        : (Platform.isAndroid
            ? DevicePlatform.android
            : DevicePlatform.unknown);

    final saveDir = await _resolveSaveDir();

    _engine = TransferEngine(
      deviceId: deviceId,
      deviceName: deviceName,
      platform: platform,
      defaultSaveDir: saveDir.path,
      onOfferCancelled: (transferId) {
        // Future.microtask fires on the next event-loop tick — instant,
        // unlike addPostFrameCallback which only fires when a frame is scheduled.
        Future.microtask(() {
          onOfferCancelledPrompt?.call(transferId);
          // On Android, force a discovery rebind so the peer list is refreshed
          // immediately after the sender cancels the transfer.
          if (Platform.isAndroid) {
            _discovery?.rebind();
          }
        });
      },
      onPeerActivity: (remoteId) => _discovery?.refreshPeer(remoteId),
      onPeerSelected: (remoteId, name) {
        peerConnectionStatus[remoteId] = PeerConnectionState.connected;
        _discovery?.refreshPeer(remoteId);
        notifyListeners();
      },
      onIncomingPairRequestPrompt: (requester) async {
        _discovery?.addKnownPeer(requester);
        if (onIncomingPairRequestPrompt != null) {
          final accepted = await onIncomingPairRequestPrompt!(requester);
          if (accepted) {
            peerConnectionStatus[requester.deviceId] =
                PeerConnectionState.connected;
            allowedReceivePeerIds.add(requester.deviceId);
            _discovery?.refreshPeer(requester.deviceId);
            notifyListeners();
          }
          return accepted;
        }
        return false;
      },
      onPairResponseReceived: (remoteId, accepted) {
        if (accepted) {
          _clearFailedTimer(remoteId);
          peerConnectionStatus[remoteId] = PeerConnectionState.connected;
          allowedReceivePeerIds.add(remoteId);
        } else {
          _markPeerFailed(remoteId);
          activePeerConnections.remove(remoteId)?.close();
        }
        _discovery?.refreshPeer(remoteId);
        notifyListeners();
      },
      onPairRequestCancelled: (requesterId) {
        Future.microtask(() {
          onPairRequestCancelledPrompt?.call(requesterId);
        });
      },
      onPeerDisconnected: (remoteId) {
        _clearFailedTimer(remoteId);
        peerConnectionStatus[remoteId] = PeerConnectionState.idle;
        activePeerConnections.remove(remoteId)?.close();
        allowedReceivePeerIds.remove(remoteId);
        notifyListeners();
      },
      onIncomingOffer: (manifest, from) async {
        _discovery?.addKnownPeer(from);
        try {
          if (!receiveModeEnabled) return null;

          // If specific receive peers are selected, only allow those peers
          if (allowedReceivePeerIds.isNotEmpty &&
              !allowedReceivePeerIds.contains(from.deviceId)) {
            return null;
          }

          if (onIncomingOfferPrompt != null) {
            final accepted = await onIncomingOfferPrompt!(manifest, from);
            if (!accepted) return null;
          }

          return p.join(saveDir.path, manifest.fileName);
        } finally {
          _discovery?.addKnownPeer(from);
        }
      },
    );
    final port = await _engine!.start();

    _engine!.sessionUpdates.listen((session) {
      if (session.status == TransferStatus.cancelled) {
        sessions.remove(session.manifest.transferId);
      } else {
        sessions[session.manifest.transferId] = session;
      }
      // When a paused sender session becomes active again, remove from
      // in-progress resume guard.
      if (session.status == TransferStatus.transferring) {
        _resumingTransferIds.remove(session.manifest.transferId);
      }
      // Push to the session-only notifier — keeps TransferProgressCards updating
      // rapidly without rebuilding the entire HomeScreen on every chunk.
      sessionNotifier.value = sessions.values.toList();
      // Notify full tree on status transitions.
      if (session.status == TransferStatus.completed ||
          session.status == TransferStatus.cancelled ||
          session.status == TransferStatus.failed ||
          session.status == TransferStatus.negotiating ||
          session.status == TransferStatus.paused) {
        notifyListeners();
      }
    });

    _discovery = DiscoveryService(
      deviceId: deviceId,
      deviceName: deviceName,
      platform: platform,
      tcpPort: port,
    );
    _discovery!.isPeerConnected =
        (id) => peerConnectionStatus[id] == PeerConnectionState.connected;
    _discovery!.peerStream.listen((updatedPeers) {
      peers = updatedPeers;
      // Auto-resume any paused sender sessions whose target peers are back online.
      _tryAutoResumeSenderSessions(updatedPeers);
      notifyListeners();
    });
    await _discovery!.start();

    _ready = true;
    notifyListeners();
  }

  /// Checks if any discovered peer matches a paused sender session and
  /// triggers a resume automatically.
  void _tryAutoResumeSenderSessions(List<PeerInfo> currentPeers) {
    if (_engine == null) return;
    for (final session in List.of(sessions.values)) {
      if (session.status != TransferStatus.paused) continue;
      if (session.userPaused) continue; // DO NOT auto-resume if the user manually paused it!
      if (session.direction != TransferDirection.sending) continue;
      final transferId = session.manifest.transferId;
      if (_resumingTransferIds.contains(transferId)) continue;

      for (final peer in currentPeers) {
        if (session.targetPeerIds.contains(peer.deviceId)) {
          _resumingTransferIds.add(transferId);
          _engine!.resumeSendTo(transferId, peer);
          break;
        }
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && Platform.isAndroid) {
      // Only re-bind the UDP socket on Android where the OS network stack may drop
      // sockets on app pause. On Windows/desktop, minimizing does not drop sockets.
      _discovery?.rebind();
    }
  }

  Future<Directory> _resolveSaveDir() async {
    if (Platform.isAndroid) {
      final downloadsDir = Directory('/storage/emulated/0/Download/SwarmDrop');
      try {
        if (!await downloadsDir.exists()) {
          await downloadsDir.create(recursive: true);
        }
        return downloadsDir;
      } catch (_) {
        final extDir = await getExternalStorageDirectory();
        if (extDir != null) {
          final target = Directory(p.join(extDir.path, 'SwarmDrop'));
          if (!await target.exists()) await target.create(recursive: true);
          return target;
        }
      }
    }
    final dir = await getApplicationDocumentsDirectory();
    final swarmDropDir = Directory(p.join(dir.path, 'SwarmDrop'));
    if (!await swarmDropDir.exists()) {
      await swarmDropDir.create(recursive: true);
    }
    return swarmDropDir;
  }

  String _guessDeviceName() {
    try {
      return Platform.localHostname.isNotEmpty
          ? Platform.localHostname
          : 'SwarmDrop device';
    } catch (_) {
      return 'SwarmDrop device';
    }
  }

  final Map<String, Timer> _failedStatusTimers = {};

  void _markPeerFailed(String deviceId) {
    _failedStatusTimers.remove(deviceId)?.cancel();
    peerConnectionStatus[deviceId] = PeerConnectionState.failed;
    _discovery?.refreshPeer(deviceId);
    notifyListeners();
    _failedStatusTimers[deviceId] = Timer(const Duration(seconds: 3), () {
      _failedStatusTimers.remove(deviceId);
      if (peerConnectionStatus[deviceId] == PeerConnectionState.failed) {
        peerConnectionStatus[deviceId] = PeerConnectionState.idle;
        _discovery?.refreshPeer(deviceId);
        notifyListeners();
      }
    });
  }

  void _clearFailedTimer(String deviceId) {
    _failedStatusTimers.remove(deviceId)?.cancel();
  }

  /// Requests a paired TCP connection with security prompt on [peer].
  Future<void> requestPairing(PeerInfo peer) async {
    final currentStatus = peerConnectionStatus[peer.deviceId];
    if (currentStatus == PeerConnectionState.connecting ||
        currentStatus == PeerConnectionState.connected) {
      return;
    }
    _clearFailedTimer(peer.deviceId);
    peerConnectionStatus[peer.deviceId] = PeerConnectionState.connecting;
    notifyListeners();
    try {
      final conn = await _engine!.connectToPeer(peer);
      activePeerConnections[peer.deviceId] = conn;
      conn.sendJson({
        'type': MsgType.pairRequest,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform.name,
      });
    } catch (e) {
      activePeerConnections.remove(peer.deviceId);
      _markPeerFailed(peer.deviceId);
    }
  }

  /// Cancels an in-flight pair request sent to [deviceId].
  Future<void> cancelPairing(String deviceId) async {
    _clearFailedTimer(deviceId);
    final conn = activePeerConnections.remove(deviceId);
    if (conn != null) {
      try {
        conn.sendJson({
          'type': MsgType.cancelPairRequest,
          'deviceId': this.deviceId,
        });
      } catch (_) {}
      try {
        await conn.close();
      } catch (_) {}
    }
    peerConnectionStatus[deviceId] = PeerConnectionState.idle;
    _discovery?.refreshPeer(deviceId);
    notifyListeners();
  }

  /// Disconnects a paired TCP connection with [deviceId].
  Future<void> disconnectPeer(String deviceId) async {
    _clearFailedTimer(deviceId);
    final conn = activePeerConnections.remove(deviceId);
    if (conn != null) {
      try {
        conn.sendJson({
          'type': MsgType.disconnect,
          'deviceId': this.deviceId,
        });
      } catch (_) {}
      try {
        await conn.close();
      } catch (_) {}
    }
    await _engine?.disconnectPeer(deviceId);
    peerConnectionStatus[deviceId] = PeerConnectionState.idle;
    allowedReceivePeerIds.remove(deviceId);
    _discovery?.refreshPeer(deviceId);
    notifyListeners();
  }

  /// Attempts a TCP handshake / pairing request with [peer].
  Future<void> verifyPeerConnection(PeerInfo peer) async {
    await requestPairing(peer);
  }

  /// Sends [file] to one or more selected peers as a single swarm.
  Future<void> sendFile(File file, List<PeerInfo> targets) async {
    if (_engine == null || targets.isEmpty) return;
    await _engine!.sendFile(file, targets);
  }

  /// Sends multiple [files] to one or more selected peers.
  Future<void> sendFiles(List<File> files, List<PeerInfo> targets) async {
    if (_engine == null || targets.isEmpty || files.isEmpty) return;
    for (final file in files) {
      await _engine!.sendFile(file, targets);
    }
  }

  void pauseTransfer(String transferId) {
    _resumingTransferIds.remove(transferId);
    final session = sessions[transferId];
    if (session != null) {
      session.userPaused = true;
      session.status = TransferStatus.paused;
      sessionNotifier.value = sessions.values.toList();
      notifyListeners();
    }
    _engine?.pauseTransfer(transferId);
  }

  Future<void> resumeTransfer(String transferId) async {
    final session = sessions[transferId];
    if (session == null) return;
    if (session.status != TransferStatus.paused &&
        session.status != TransferStatus.failed) {
      return;
    }
    session.userPaused = false;

    if (session.direction == TransferDirection.receiving) {
      // Reconnect the receiver → sender socket if it dropped during pause.
      // Only needed when the socket is gone; engine.resumeTransfer handles
      // sending MsgType.resume over any live connections.
      final senderId = session.manifest.senderId;
      final senderPeer =
          peers.where((p) => p.deviceId == senderId).firstOrNull;
      if (senderPeer != null) {
        await _engine?.reconnectReceiverToSender(transferId, senderPeer);
      }
    }
    // engine.resumeTransfer sends MsgType.resume to all existing swarm
    // connections and re-opens the ChunkStore. It does NOT re-send OFFER,
    // so the receiver will NOT show the accept dialog again.
    await _engine?.resumeTransfer(transferId);
    sessionNotifier.value = sessions.values.toList();
    notifyListeners();
  }

  void cancelTransfer(String transferId) {
    _resumingTransferIds.remove(transferId);
    _engine?.cancelTransfer(transferId);
    // Remove the cancelled session from the local map so it disappears from UI.
    sessions.remove(transferId);
    sessionNotifier.value = sessions.values.toList();
    // On Android, force a discovery rebind after cancel so the peer list
    // is immediately refreshed in the UI (avoids the "no devices visible"
    // state that can linger after a cancelled transfer).
    if (Platform.isAndroid) {
      _discovery?.rebind();
    }
    notifyListeners();
  }

  void setReceiveMode(bool enabled) {
    receiveModeEnabled = enabled;
    notifyListeners();
  }

  void toggleAllowedReceivePeer(String deviceId) {
    if (allowedReceivePeerIds.contains(deviceId)) {
      allowedReceivePeerIds.remove(deviceId);
    } else {
      allowedReceivePeerIds.add(deviceId);
    }
    notifyListeners();
  }

  List<TransferSession> get activeSessions => sessions.values
      .where((s) =>
          s.status == TransferStatus.transferring ||
          s.status == TransferStatus.negotiating)
      .toList();

  List<TransferSession> get interruptedSessions =>
      sessions.values.where((s) => s.status == TransferStatus.paused).toList();

  List<TransferSession> get finishedSessions => sessions.values
      .where((s) => s.status == TransferStatus.completed)
      .toList();

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final timer in _failedStatusTimers.values) {
      timer.cancel();
    }
    _failedStatusTimers.clear();
    sessionNotifier.dispose();
    _discovery?.stop();
    _engine?.dispose();
    super.dispose();
  }
}
