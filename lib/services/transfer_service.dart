import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../core/models/file_manifest.dart';
import '../core/models/peer_info.dart';
import '../core/models/text_snippet.dart';
import '../core/models/transfer_session.dart';
import '../core/network/discovery_service.dart';
import '../core/network/peer_connection.dart';
import '../core/network/protocol.dart';
import '../core/transfer/transfer_engine.dart';
import '../ui/widgets/peer_tile.dart';

const _uuid = Uuid();

class IncomingOfferDecision {
  final bool accepted;
  final bool alwaysAcceptPeer;

  const IncomingOfferDecision({
    required this.accepted,
    this.alwaysAcceptPeer = false,
  });
}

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
  final snippetNotifier = ValueNotifier<List<TextSnippetItem>>([]);
  final List<TextSnippetItem> snippets = [];

  bool receiveModeEnabled = true;
  final Set<String> allowedReceivePeerIds = {};
  final Set<String> autoAcceptPeerIds = {};
  final Map<String, Future<bool>> _batchDecisions = {};
  final Map<String, Timer> _batchExpiryTimers = {};

  Future<IncomingOfferDecision?> Function(FileManifest manifest, PeerInfo from)?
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
  String? initError;
  bool _initializing = false;
  bool _disposed = false;
  bool _wakelockHeld = false;
  StreamSubscription<TransferSession>? _sessionSub;
  StreamSubscription<List<PeerInfo>>? _peerSub;

  final Map<String, TransferStatus> _lastSessionStatuses = {};

  /// Track which paused sender transfers are currently being auto-resumed
  /// to avoid launching duplicate reconnection attempts.
  final Set<String> _resumingTransferIds = {};

  static String sanitizeFileName(String rawName) {
    // Handle both Windows and POSIX separators regardless of host OS.
    final normalized = rawName.replaceAll('\\', '/');
    final base = normalized.split('/').last.trim();
    final cleaned = base.replaceAll(RegExp(r'[\x00-\x1f<>:"/\\|?*]'), '_');
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
      return 'received_file';
    }
    return cleaned;
  }

  /// Sanitizes a multi-segment relative path inside a folder/batch transfer,
  /// stripping traversal segments (`..`, `.`), drive letters, and invalid chars.
  static String sanitizeRelativePath(
    String rawRelativePath, {
    required String fallbackFileName,
  }) {
    final normalized = rawRelativePath.replaceAll('\\', '/');
    final segments = <String>[];
    for (final rawSeg in normalized.split('/')) {
      final seg = rawSeg.trim();
      if (seg.isEmpty || seg == '.' || seg == '..') continue;
      if (segments.isEmpty && RegExp(r'^[A-Za-z]:$').hasMatch(seg)) continue;
      segments.add(sanitizeFileName(seg));
    }
    if (segments.isEmpty) {
      return sanitizeFileName(fallbackFileName);
    }
    return p.joinAll(segments);
  }

  String _uniqueDestinationPath(
    Directory saveDir,
    String rawName, {
    String relativePath = '',
  }) {
    final safeRel = relativePath.isNotEmpty
        ? sanitizeRelativePath(relativePath, fallbackFileName: rawName)
        : sanitizeFileName(rawName);
    var candidate = p.join(saveDir.path, safeRel);
    final parent = Directory(p.dirname(candidate));
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }
    if (!File(candidate).existsSync() &&
        !File('$candidate.tmp').existsSync()) {
      return candidate;
    }
    final dirPath = p.dirname(candidate);
    final fileName = p.basename(candidate);
    final stem = p.basenameWithoutExtension(fileName);
    final ext = p.extension(fileName);
    int counter = 1;
    while (true) {
      candidate = p.join(dirPath, '$stem ($counter)$ext');
      if (!File(candidate).existsSync() &&
          !File('$candidate.tmp').existsSync()) {
        return candidate;
      }
      counter++;
    }
  }

  Future<File?> _prefsFile() async {
    try {
      final dir = await getApplicationSupportDirectory();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return File(p.join(dir.path, 'swarmdrop_prefs.json'));
    } catch (_) {
      return null;
    }
  }

  Future<String?> _loadPrefs() async {
    final file = await _prefsFile();
    if (file == null || !await file.exists()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, dynamic>) {
        final rawAuto = decoded['autoAcceptPeerIds'];
        if (rawAuto is List) {
          autoAcceptPeerIds
            ..clear()
            ..addAll(rawAuto.whereType<String>());
        }
        final savedId = decoded['deviceId'];
        if (savedId is String && savedId.isNotEmpty) {
          return savedId;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _savePrefs() async {
    final file = await _prefsFile();
    if (file == null) return;
    try {
      await file.writeAsString(
        jsonEncode({
          'deviceId': deviceId,
          'autoAcceptPeerIds': autoAcceptPeerIds.toList(),
        }),
        flush: true,
      );
    } catch (_) {}
  }

  Future<void> initialize() async {
    if (_ready || _initializing || _disposed) return;
    _initializing = true;
    initError = null;
    WidgetsBinding.instance.addObserver(this);
    try {
      final savedDeviceId = await _loadPrefs();
      deviceId = savedDeviceId ?? _uuid.v4();
      deviceName = _guessDeviceName();
      platform = Platform.isWindows
          ? DevicePlatform.windows
          : (Platform.isAndroid
              ? DevicePlatform.android
              : DevicePlatform.unknown);
      if (savedDeviceId == null) {
        unawaited(_savePrefs());
      }

      final saveDir = await _resolveSaveDir();
      if (_disposed) return;

      _engine = TransferEngine(
        deviceId: deviceId,
        deviceName: deviceName,
        platform: platform,
        defaultSaveDir: saveDir.path,
        onTextSnippetReceived: (snippet) {
          snippets.insert(0, snippet);
          if (snippets.length > 50) {
            snippets.removeRange(50, snippets.length);
          }
          snippetNotifier.value = List.of(snippets);
          notifyListeners();
        },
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

            final accepted = await _resolveOfferDecision(manifest, from);
            if (!accepted) return null;

            return _uniqueDestinationPath(
              saveDir,
              manifest.fileName,
              relativePath: manifest.relativePath,
            );
          } finally {
            _discovery?.addKnownPeer(from);
          }
        },
      );
      final port = await _engine!.start();
      if (_disposed) return;

      _sessionSub = _engine!.sessionUpdates.listen((session) {
        final tId = session.manifest.transferId;
        final prevStatus = _lastSessionStatuses[tId];
        if (session.status == TransferStatus.cancelled) {
          sessions.remove(tId);
          _lastSessionStatuses.remove(tId);
        } else {
          sessions[tId] = session;
          _lastSessionStatuses[tId] = session.status;
        }
        // When a paused sender session becomes active again, remove from
        // in-progress resume guard.
        if (session.status == TransferStatus.transferring) {
          _resumingTransferIds.remove(tId);
        }
        _syncWakelock();
        // Push to the session-only notifier — keeps TransferProgressCards updating
        // rapidly without rebuilding the entire HomeScreen on every chunk.
        sessionNotifier.value = sessions.values.toList();
        // Notify full tree whenever status transitions (including remote
        // pause <-> transferring).
        if (prevStatus != session.status) {
          notifyListeners();
        }
      });

      _discovery = DiscoveryService(
        deviceId: deviceId,
        deviceName: deviceName,
        platform: platform,
        tcpPort: port,
      );
      _discovery!.isPeerConnected = (id) =>
          peerConnectionStatus[id] == PeerConnectionState.connected ||
          peerConnectionStatus[id] == PeerConnectionState.connecting;
      _peerSub = _discovery!.peerStream.listen((updatedPeers) {
        peers = updatedPeers;
        final currentPeerIds = updatedPeers.map((p) => p.deviceId).toSet();
        peerConnectionStatus.removeWhere((id, status) =>
            !currentPeerIds.contains(id) && !activePeerConnections.containsKey(id));
        // Auto-resume any paused sender sessions whose target peers are back online.
        _tryAutoResumeSenderSessions(updatedPeers);
        notifyListeners();
      });
      await _discovery!.start();
      if (_disposed) return;

      _ready = true;
      notifyListeners();
    } catch (e) {
      initError = e.toString();
      notifyListeners();
    } finally {
      _initializing = false;
    }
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
    if (state == AppLifecycleState.resumed) {
      _discovery?.rebind();
    } else if (state == AppLifecycleState.detached) {
      _discovery?.sendGoodbye();
    }
  }

  Future<Directory> _resolveSaveDir() async {
    if (Platform.isAndroid) {
      final downloadsDir = Directory('/storage/emulated/0/Download/SwarmDrop');
      try {
        if (!await downloadsDir.exists()) {
          await downloadsDir.create(recursive: true);
        }
        // Verify actual write access (Android 11+ Scoped Storage may deny
        // writing even if the directory exists).
        final probe = File(p.join(downloadsDir.path, '.swarmdrop_probe'));
        await probe.writeAsString('ok', flush: true);
        await probe.delete();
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

  void _syncWakelock() {
    final shouldHold = activeSessions.isNotEmpty;
    if (shouldHold == _wakelockHeld) return;
    _wakelockHeld = shouldHold;
    try {
      if (shouldHold) {
        WakelockPlus.enable();
      } else {
        WakelockPlus.disable();
      }
    } catch (_) {}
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
        'tcpPort': _discovery?.tcpPort ?? _engine?.server.port ?? 51821,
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

  /// Collects files recursively from mixed file/directory [paths] while
  /// preserving POSIX relative paths for subdirectories.
  static Future<List<({File file, String relativePath, int size})>>
      collectSendEntries(List<String> paths) async {
    final entries = <({File file, String relativePath, int size})>[];
    final seenPaths = <String>{};

    for (final rawPath in paths) {
      if (rawPath.isEmpty) continue;
      final type = await FileSystemEntity.type(rawPath, followLinks: false);
      if (type == FileSystemEntityType.file) {
        final f = File(rawPath);
        final canonical = p.normalize(f.absolute.path);
        if (!seenPaths.add(canonical)) continue;
        final size = await f.length();
        entries.add((file: f, relativePath: p.basename(rawPath), size: size));
      } else if (type == FileSystemEntityType.directory) {
        final dir = Directory(rawPath);
        final rootName = p.basename(p.normalize(dir.absolute.path));
        await for (final entity
            in dir.list(recursive: true, followLinks: false)) {
          if (entity is! File) continue;
          final canonical = p.normalize(entity.absolute.path);
          if (!seenPaths.add(canonical)) continue;
          final innerRel = p.relative(entity.path, from: dir.path);
          final posixRel = p.posix.joinAll([
            if (rootName.isNotEmpty && rootName != '.' && rootName != '..')
              rootName,
            ...p.split(innerRel),
          ]);
          final size = await entity.length();
          entries.add((file: entity, relativePath: posixRel, size: size));
        }
      }
    }
    return entries;
  }

  Future<bool> _resolveOfferDecision(
      FileManifest manifest, PeerInfo from) async {
    if (autoAcceptPeerIds.contains(from.deviceId)) {
      return true;
    }
    if (onIncomingOfferPrompt == null) {
      return true;
    }
    final batchId = manifest.batchId;
    if (batchId != null && batchId.isNotEmpty) {
      final existing = _batchDecisions[batchId];
      if (existing != null) {
        return await existing;
      }
      final decisionFuture = () async {
        final decision = await onIncomingOfferPrompt!(manifest, from);
        if (decision != null && decision.alwaysAcceptPeer) {
          setPeerAutoAccept(from.deviceId, true);
        }
        return decision?.accepted ?? false;
      }();
      _batchDecisions[batchId] = decisionFuture;
      _batchExpiryTimers.remove(batchId)?.cancel();
      _batchExpiryTimers[batchId] = Timer(const Duration(minutes: 2), () {
        _batchDecisions.remove(batchId);
        _batchExpiryTimers.remove(batchId);
      });
      return await decisionFuture;
    }

    final decision = await onIncomingOfferPrompt!(manifest, from);
    if (decision != null && decision.alwaysAcceptPeer) {
      setPeerAutoAccept(from.deviceId, true);
    }
    return decision?.accepted ?? false;
  }

  /// Sends [file] to one or more selected peers as a single swarm.
  Future<void> sendFile(File file, List<PeerInfo> targets) async {
    if (_engine == null || targets.isEmpty) return;
    await _engine!.sendFile(file, targets);
  }

  /// Sends multiple [files] to one or more selected peers as a single batch.
  Future<void> sendFiles(List<File> files, List<PeerInfo> targets) async {
    await sendPaths(files.map((f) => f.path).toList(), targets);
  }

  /// Sends any combination of file and folder [paths], recursively expanding
  /// folders and bundling multiple items under a shared batch prompt.
  /// Returns the number of queued files.
  Future<int> sendPaths(List<String> paths, List<PeerInfo> targets) async {
    if (_engine == null || targets.isEmpty || paths.isEmpty) return 0;
    final entries = await collectSendEntries(paths);
    if (entries.isEmpty) return 0;

    if (entries.length == 1 &&
        !entries.first.relativePath.contains('/') &&
        !entries.first.relativePath.contains('\\')) {
      await _engine!.sendFile(entries.first.file, targets);
      return 1;
    }

    final batchId = _uuid.v4();
    final batchCount = entries.length;
    final totalBytes = entries.fold<int>(0, (sum, e) => sum + e.size);
    for (final entry in entries) {
      await _engine!.sendFile(
        entry.file,
        targets,
        relativePath: entry.relativePath,
        batchId: batchId,
        batchCount: batchCount,
        batchTotalBytes: totalBytes,
      );
    }
    return entries.length;
  }

  /// Sends a short text or URL snippet to [targets].
  Future<bool> sendTextSnippet(String text, List<PeerInfo> targets) async {
    final trimmed = text.trim();
    if (_engine == null || targets.isEmpty || trimmed.isEmpty) return false;
    final id = _uuid.v4();
    final ok = await _engine!.sendTextSnippet(trimmed, targets, snippetId: id);
    if (ok) {
      snippets.insert(
        0,
        TextSnippetItem(
          id: id,
          senderId: deviceId,
          senderName: deviceName,
          text: trimmed,
          timestamp: DateTime.now(),
          isOutgoing: true,
        ),
      );
      if (snippets.length > 50) {
        snippets.removeRange(50, snippets.length);
      }
      snippetNotifier.value = List.of(snippets);
      notifyListeners();
    }
    return ok;
  }

  void removeSnippet(String snippetId) {
    snippets.removeWhere((s) => s.id == snippetId);
    snippetNotifier.value = List.of(snippets);
    notifyListeners();
  }

  void clearSnippets() {
    snippets.clear();
    snippetNotifier.value = const [];
    notifyListeners();
  }

  void pauseBatch(String batchId, TransferDirection direction) {
    for (final s in List.of(sessions.values)) {
      if (s.manifest.batchId == batchId &&
          s.direction == direction &&
          (s.status == TransferStatus.transferring ||
              s.status == TransferStatus.negotiating)) {
        pauseTransfer(s.manifest.transferId);
      }
    }
  }

  Future<void> resumeBatch(String batchId, TransferDirection direction) async {
    for (final s in List.of(sessions.values)) {
      if (s.manifest.batchId == batchId &&
          s.direction == direction &&
          (s.status == TransferStatus.paused ||
              s.status == TransferStatus.failed)) {
        await resumeTransfer(s.manifest.transferId);
      }
    }
  }

  void cancelBatch(String batchId, TransferDirection direction) {
    for (final s in List.of(sessions.values)) {
      if (s.manifest.batchId == batchId && s.direction == direction) {
        cancelTransfer(s.manifest.transferId);
      }
    }
  }

  void pauseTransfer(String transferId) {
    _resumingTransferIds.remove(transferId);
    final session = sessions[transferId];
    if (session != null) {
      session.userPaused = true;
      session.status = TransferStatus.paused;
      _lastSessionStatuses[transferId] = TransferStatus.paused;
      sessionNotifier.value = sessions.values.toList();
      _syncWakelock();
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

    if (session.direction == TransferDirection.sending) {
      final resumedOverLiveConn =
          await (_engine?.resumeTransfer(transferId) ?? Future.value(false));
      if (!resumedOverLiveConn) {
        bool reoffered = false;
        for (final peer in peers) {
          if (session.targetPeerIds.contains(peer.deviceId)) {
            await _engine?.resumeSendTo(transferId, peer);
            reoffered = true;
          }
        }
        if (!reoffered) {
          session.status = TransferStatus.paused;
          _lastSessionStatuses[transferId] = TransferStatus.paused;
        }
      }
      sessionNotifier.value = sessions.values.toList();
      _syncWakelock();
      notifyListeners();
      return;
    } else {
      final resumedOverLiveConn =
          await (_engine?.resumeTransfer(transferId) ?? Future.value(false));
      if (!resumedOverLiveConn) {
        final senderId = session.manifest.senderId;
        final senderPeer =
            peers.where((p) => p.deviceId == senderId).firstOrNull;
        if (senderPeer != null) {
          await _engine?.reconnectReceiverToSender(transferId, senderPeer);
          session.status = TransferStatus.paused;
          await _engine?.resumeTransfer(transferId);
        } else {
          session.status = TransferStatus.paused;
          _lastSessionStatuses[transferId] = TransferStatus.paused;
        }
      }
    }
    sessionNotifier.value = sessions.values.toList();
    _syncWakelock();
    notifyListeners();
  }

  /// Dismisses a completed or failed session from the local list without
  /// cancelling the transfer on remote peers.
  void dismissTransfer(String transferId) {
    _resumingTransferIds.remove(transferId);
    _engine?.dismissTransfer(transferId);
    sessions.remove(transferId);
    sessionNotifier.value = sessions.values.toList();
    _syncWakelock();
    notifyListeners();
  }

  void cancelTransfer(String transferId) {
    _resumingTransferIds.remove(transferId);
    final session = sessions[transferId];
    if (session != null && session.status == TransferStatus.completed) {
      dismissTransfer(transferId);
      return;
    }
    _engine?.cancelTransfer(transferId);
    // Remove the cancelled session from the local map so it disappears from UI.
    sessions.remove(transferId);
    sessionNotifier.value = sessions.values.toList();
    _syncWakelock();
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

  void setPeerAutoAccept(String peerDeviceId, bool enabled) {
    if (enabled) {
      autoAcceptPeerIds.add(peerDeviceId);
    } else {
      autoAcceptPeerIds.remove(peerDeviceId);
    }
    unawaited(_savePrefs());
    notifyListeners();
  }

  bool isPeerAutoAccepted(String peerDeviceId) =>
      autoAcceptPeerIds.contains(peerDeviceId);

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
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _sessionSub?.cancel();
    _peerSub?.cancel();
    for (final timer in _batchExpiryTimers.values) {
      timer.cancel();
    }
    _batchExpiryTimers.clear();
    for (final timer in _failedStatusTimers.values) {
      timer.cancel();
    }
    _failedStatusTimers.clear();
    for (final conn in activePeerConnections.values) {
      conn.close();
    }
    activePeerConnections.clear();
    if (_wakelockHeld) {
      _wakelockHeld = false;
      try {
        WakelockPlus.disable();
      } catch (_) {}
    }
    sessionNotifier.dispose();
    snippetNotifier.dispose();
    _discovery?.stop();
    _engine?.dispose();
    super.dispose();
  }
}
