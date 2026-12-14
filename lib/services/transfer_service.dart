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
import '../core/network/tls_identity.dart';
import '../core/storage/chunk_store.dart';
import '../core/transfer/transfer_engine.dart';
import '../ui/widgets/peer_tile.dart';
import 'background_service.dart';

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
  static const int maxDeviceNameLength = 40;

  late final String deviceId;
  String deviceName = 'This device';
  String _defaultDeviceName = 'SwarmDrop device';
  String? customDeviceName;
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
  bool backgroundModeEnabled = true;
  bool encryptFileTransfers = false;
  final BackgroundPlatformBridge _backgroundBridge = BackgroundPlatformBridge();
  bool? _lastBgEnabled;
  int? _lastBgActiveCount;
  bool _notifPermRequested = false;
  final Set<String> allowedReceivePeerIds = {};
  final Set<String> autoAcceptPeerIds = {};
  final Map<String, String> trustedPeerFingerprints = {};
  Timer? _pendingSendsSaveTimer;
  final Map<String, Future<bool>> _batchDecisions = {};
  final Map<String, Timer> _batchExpiryTimers = {};

  Future<IncomingOfferDecision?> Function(FileManifest manifest, PeerInfo from)?
      onIncomingOfferPrompt;
  void Function(String transferId)? onOfferCancelledPrompt;
  Future<bool> Function(PeerInfo requester)? onIncomingPairRequestPrompt;
  void Function(String requesterDeviceId)? onPairRequestCancelledPrompt;
  void Function(String peerName, String expectedFp, String actualFp)?
      onSecurityWarning;

  /// Active TCP connections to paired peers.
  final Map<String, PeerConnection> activePeerConnections = {};

  /// Peers that have been verified/paired via a TCP handshake.
  final Map<String, PeerConnectionState> peerConnectionStatus = {};

  /// Optional explicit subset of connected peer deviceIds selected for
  /// One-to-Many / Group Drop broadcasts (empty = all connected peers).
  final Set<String> selectedTargetIds = {};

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

  Future<Directory?> _appSupportDir() async {
    try {
      final dir = await getApplicationSupportDirectory();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    } catch (_) {
      return null;
    }
  }

  Future<File?> _prefsFile() async {
    final dir = await _appSupportDir();
    if (dir == null) return null;
    return File(p.join(dir.path, 'swarmdrop_prefs.json'));
  }

  Future<File?> _pendingSendsFile() async {
    final dir = await _appSupportDir();
    if (dir == null) return null;
    return File(p.join(dir.path, 'pending_sends.json'));
  }

  /// Persists unfinished outgoing [TransferSession] entries to [file] so
  /// paused/interrupted sends reappear ready to resume after an app restart.
  static Future<void> savePendingSendsToFile(
    File file,
    Iterable<TransferSession> allSessions,
  ) async {
    final records = <Map<String, dynamic>>[];
    for (final s in allSessions) {
      if (s.direction != TransferDirection.sending) continue;
      if (s.status == TransferStatus.completed ||
          s.status == TransferStatus.cancelled ||
          s.savePath.isEmpty) {
        continue;
      }
      records.add({
        'manifest': s.manifest.toJson(),
        'sourcePath': s.savePath,
        'targetPeerIds': s.targetPeerIds.toList(),
        'userPaused': s.userPaused,
        'peerHaveMap': {
          for (final e in s.peerHaveMap.entries) e.key: e.value.toList(),
        },
      });
    }
    try {
      if (records.isEmpty) {
        if (await file.exists()) {
          await file.delete();
        }
      } else {
        await file.writeAsString(jsonEncode(records), flush: true);
      }
    } catch (_) {}
  }

  static Future<List<TransferSession>> loadPendingSendsFromFile(
      File file) async {
    if (!await file.exists()) return const [];
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) return const [];
      final restored = <TransferSession>[];
      for (final raw in decoded) {
        if (raw is! Map) continue;
        final map = Map<String, dynamic>.from(raw);
        final rawManifest = map['manifest'];
        final sourcePath = map['sourcePath'];
        if (rawManifest is! Map || sourcePath is! String || sourcePath.isEmpty) {
          continue;
        }
        if (!File(sourcePath).existsSync()) continue;

        final manifest =
            FileManifest.fromJson(Map<String, dynamic>.from(rawManifest));
        final session = TransferSession(
          manifest: manifest,
          direction: TransferDirection.sending,
          savePath: sourcePath,
          status: TransferStatus.paused,
          userPaused: true,
        );
        for (int i = 0; i < session.haveBitset.length; i++) {
          session.haveBitset[i] = 1;
        }
        final rawTargets = map['targetPeerIds'];
        if (rawTargets is List) {
          session.targetPeerIds.addAll(rawTargets.whereType<String>());
        }
        final rawPeerHave = map['peerHaveMap'];
        if (rawPeerHave is Map) {
          int maxPeerBytes = 0;
          for (final e in rawPeerHave.entries) {
            if (e.key is! String || e.value is! List) continue;
            final set = (e.value as List).whereType<num>().map((n) => n.toInt()).toSet();
            session.peerHaveMap[e.key as String] = set;
            int bytes = 0;
            for (final idx in set) {
              if (idx >= 0 && idx < manifest.chunks.length) {
                bytes += manifest.chunks[idx].length;
              }
            }
            if (bytes > maxPeerBytes) maxPeerBytes = bytes;
          }
          session.bytesTransferred = maxPeerBytes;
        }
        restored.add(session);
      }
      return restored;
    } catch (_) {
      return const [];
    }
  }

  void _scheduleSavePendingSends() {
    _pendingSendsSaveTimer?.cancel();
    _pendingSendsSaveTimer = Timer(const Duration(milliseconds: 250), () {
      _pendingSendsSaveTimer = null;
      unawaited(_flushPendingSends());
    });
  }

  Future<void> _flushPendingSends() async {
    final file = await _pendingSendsFile();
    if (file == null) return;
    await savePendingSendsToFile(file, sessions.values);
  }

  void _savePendingSendsSyncIfNeeded() {
    _pendingSendsSaveTimer?.cancel();
    _pendingSendsSaveTimer = null;
    unawaited(_flushPendingSends());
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
        final rawPins = decoded['trustedPeerFingerprints'];
        if (rawPins is Map) {
          trustedPeerFingerprints.clear();
          for (final e in rawPins.entries) {
            if (e.key is String && e.value is String && (e.value as String).isNotEmpty) {
              trustedPeerFingerprints[e.key as String] = e.value as String;
            }
          }
        }
        final savedBg = decoded['backgroundModeEnabled'];
        if (savedBg is bool) {
          backgroundModeEnabled = savedBg;
        }
        final savedTls = decoded['encryptFileTransfers'];
        if (savedTls is bool) {
          encryptFileTransfers = savedTls;
        }
        final savedCustomName = decoded['customDeviceName'];
        if (savedCustomName is String) {
          final cleaned = sanitizeDeviceName(savedCustomName);
          customDeviceName = cleaned.isNotEmpty ? cleaned : null;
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
          if (customDeviceName != null) 'customDeviceName': customDeviceName,
          'autoAcceptPeerIds': autoAcceptPeerIds.toList(),
          'trustedPeerFingerprints': trustedPeerFingerprints,
          'backgroundModeEnabled': backgroundModeEnabled,
          'encryptFileTransfers': encryptFileTransfers,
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
      _defaultDeviceName = await _resolveDefaultDeviceName();
      if (_disposed) return;
      deviceName = (customDeviceName != null && customDeviceName!.isNotEmpty)
          ? customDeviceName!
          : _defaultDeviceName;
      platform = Platform.isWindows
          ? DevicePlatform.windows
          : (Platform.isAndroid
              ? DevicePlatform.android
              : DevicePlatform.unknown);
      if (savedDeviceId == null) {
        unawaited(_savePrefs());
      }

      _backgroundBridge.init(
        onUserStoppedFromSystem: () {
          setBackgroundMode(false);
        },
        onAppClosed: shutdownForClose,
      );
      if (backgroundModeEnabled && Platform.isAndroid && !_notifPermRequested) {
        _notifPermRequested = true;
        unawaited(_backgroundBridge.requestNotificationPermissionIfNeeded());
      }
      _syncBackgroundService(force: true);

      final saveDir = await _resolveSaveDir();
      if (_disposed) return;

      final supportDir = await _appSupportDir();
      final tlsIdentity = supportDir != null
          ? await TlsIdentity.loadOrCreate(supportDir, commonName: deviceId)
          : await TlsIdentity.generate(commonName: deviceId);
      if (_disposed) return;

      _engine = TransferEngine(
        deviceId: deviceId,
        deviceName: deviceName,
        platform: platform,
        defaultSaveDir: saveDir.path,
        encryptFileTransfers: encryptFileTransfers,
        tlsIdentity: tlsIdentity,
        onVerifyPeerCertificate: (peerId, actualFp, {isPairing = false}) {
          final pinned = trustedPeerFingerprints[peerId];
          if (!isPairing && pinned != null && pinned.isNotEmpty && pinned != actualFp) {
            final peerName = peers
                    .where((p) => p.deviceId == peerId)
                    .map((p) => p.deviceName)
                    .firstOrNull ??
                peerId;
            Future.microtask(() {
              onSecurityWarning?.call(peerName, pinned, actualFp);
            });
            return false;
          }
          return true;
        },
        onPeerFingerprintVerified: (peerId, fp) {
          if (fp == null || fp.isEmpty) return;
          if (!trustedPeerFingerprints.containsKey(peerId)) {
            trustedPeerFingerprints[peerId] = fp;
            unawaited(_savePrefs());
          }
        },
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
          _discovery?.updatePeerName(remoteId, name);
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
            final fp = activePeerConnections[remoteId]?.peerFingerprint;
            if (fp != null && fp.isNotEmpty) {
              trustedPeerFingerprints[remoteId] = fp;
              unawaited(_savePrefs());
            }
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
          selectedTargetIds.remove(remoteId);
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
          session.peerNames[deviceId] = deviceName;
          for (final p in peers) {
            session.peerNames[p.deviceId] = p.deviceName;
          }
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
          _scheduleSavePendingSends();
          notifyListeners();
        } else if (session.direction == TransferDirection.sending) {
          _scheduleSavePendingSends();
        }
      });

      await _restoreInterruptedTransfers(saveDir);

      _discovery = DiscoveryService(
        deviceId: deviceId,
        deviceName: deviceName,
        platform: platform,
        tcpPort: port,
        fastPort: _engine!.advertisedFastPort,
        certFingerprint: _engine!.certFingerprint,
      );
      _discovery!.isPeerConnected = (id) =>
          peerConnectionStatus[id] == PeerConnectionState.connected ||
          peerConnectionStatus[id] == PeerConnectionState.connecting;
      _peerSub = _discovery!.peerStream.listen((updatedPeers) {
        peers = updatedPeers;
        final currentPeerIds = updatedPeers.map((p) => p.deviceId).toSet();
        peerConnectionStatus.removeWhere((id, status) =>
            !currentPeerIds.contains(id) && !activePeerConnections.containsKey(id));
        selectedTargetIds.removeWhere(
            (id) => peerConnectionStatus[id] != PeerConnectionState.connected);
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
    _syncBackgroundService();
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

  void _syncBackgroundService({bool force = false}) {
    if (_disposed) return;
    final active = activeSessions;
    final count = active.length;
    if (!force &&
        _lastBgEnabled == backgroundModeEnabled &&
        _lastBgActiveCount == count) {
      return;
    }
    _lastBgEnabled = backgroundModeEnabled;
    _lastBgActiveCount = count;

    if ((backgroundModeEnabled || count > 0) &&
        Platform.isAndroid &&
        !_notifPermRequested) {
      _notifPermRequested = true;
      unawaited(_backgroundBridge.requestNotificationPermissionIfNeeded());
    }

    final summary = count > 0
        ? 'Active: $count transfer${count == 1 ? '' : 's'}'
        : 'Ready in background';
    unawaited(_backgroundBridge.syncState(
      backgroundModeEnabled: backgroundModeEnabled,
      hasActiveTransfers: count > 0,
      activeCount: count,
      summary: summary,
    ));
  }

  void setBackgroundMode(bool enabled) {
    if (backgroundModeEnabled == enabled) return;
    backgroundModeEnabled = enabled;
    unawaited(_savePrefs());
    _syncBackgroundService(force: true);
    notifyListeners();
  }

  static String sanitizeDeviceName(String raw) {
    final collapsed = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (collapsed.isEmpty) return '';
    if (collapsed.length <= maxDeviceNameLength) return collapsed;
    return collapsed.substring(0, maxDeviceNameLength).trimRight();
  }

  String get defaultDeviceName => _defaultDeviceName;
  bool get hasCustomDeviceName =>
      customDeviceName != null && customDeviceName!.isNotEmpty;

  /// Updates the discoverable device name (or resets to the default
  /// model/hostname when [newName] is null or blank) and re-announces on LAN.
  Future<void> setDeviceName(String? newName) async {
    final cleaned = newName == null ? '' : sanitizeDeviceName(newName);
    if (cleaned.isEmpty) {
      customDeviceName = null;
      deviceName = _defaultDeviceName;
    } else {
      customDeviceName = cleaned;
      deviceName = cleaned;
    }

    _engine?.updateDeviceName(deviceName);
    if (_discovery != null) {
      unawaited(_discovery!.updateLocalDeviceName(deviceName));
    }

    for (final entry in List.of(activePeerConnections.entries)) {
      try {
        entry.value.sendJson({
          'type': MsgType.hello,
          'deviceId': deviceId,
          'deviceName': deviceName,
          'platform': platform.name,
          'tcpPort': _discovery?.tcpPort ?? _engine?.server.port ?? 51821,
          if ((_engine?.advertisedFastPort ?? 0) > 0)
            'fastPort': _engine!.advertisedFastPort,
        });
      } catch (_) {}
    }

    unawaited(_savePrefs());
    notifyListeners();
  }

  Future<String> _resolveDefaultDeviceName() async {
    if (Platform.isAndroid) {
      final model = await _backgroundBridge.getDeviceModel();
      if (model != null) {
        final cleaned = sanitizeDeviceName(model);
        if (cleaned.isNotEmpty) return cleaned;
      }
    }
    return _guessDeviceName();
  }

  String _guessDeviceName() {
    try {
      final host = sanitizeDeviceName(Platform.localHostname);
      if (host.isNotEmpty) {
        if (Platform.isAndroid && host.toLowerCase() == 'localhost') {
          return 'Android device';
        }
        return host;
      }
    } catch (_) {}
    return Platform.isAndroid ? 'Android device' : 'SwarmDrop device';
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
      final conn = await _engine!.connectToPeer(peer, isPairing: true);
      activePeerConnections[peer.deviceId] = conn;
      final fp = conn.peerFingerprint ?? peer.certFingerprint;
      if (fp.isNotEmpty) {
        trustedPeerFingerprints[peer.deviceId] = fp;
        unawaited(_savePrefs());
      }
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
    selectedTargetIds.remove(deviceId);
    _discovery?.refreshPeer(deviceId);
    notifyListeners();
  }

  List<PeerInfo> get connectedPeers => peers
      .where((p) =>
          peerConnectionStatus[p.deviceId] == PeerConnectionState.connected)
      .toList();

  /// Effective recipients for a new send/drop: explicitly selected targets if
  /// any are checked, otherwise all connected peers.
  List<PeerInfo> get activeSendTargets {
    final connected = connectedPeers;
    if (selectedTargetIds.isEmpty) return connected;
    final filtered =
        connected.where((p) => selectedTargetIds.contains(p.deviceId)).toList();
    return filtered.isNotEmpty ? filtered : connected;
  }

  bool isTargetSelected(String deviceId) =>
      selectedTargetIds.contains(deviceId);

  void toggleTargetSelection(String deviceId) {
    if (peerConnectionStatus[deviceId] != PeerConnectionState.connected) return;
    if (selectedTargetIds.contains(deviceId)) {
      selectedTargetIds.remove(deviceId);
    } else {
      selectedTargetIds.add(deviceId);
    }
    notifyListeners();
  }

  void selectAllConnectedTargets() {
    for (final p in connectedPeers) {
      selectedTargetIds.add(p.deviceId);
    }
    notifyListeners();
  }

  void clearSelectedTargets() {
    if (selectedTargetIds.isEmpty) return;
    selectedTargetIds.clear();
    notifyListeners();
  }

  /// Requests pairing with all nearby idle devices at once (Group / Classroom mode).
  Future<void> connectAllIdlePeers() async {
    final idle = peers
        .where((p) =>
            (peerConnectionStatus[p.deviceId] ?? PeerConnectionState.idle) ==
            PeerConnectionState.idle)
        .toList();
    for (final p in idle) {
      unawaited(requestPairing(p));
    }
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

  TransferSession? _findResumableOutgoingSession(
      File file, List<PeerInfo> targets) {
    final targetIds = targets.map((t) => t.deviceId).toSet();
    final len = file.lengthSync();
    final normPath = p.normalize(file.path);
    for (final s in sessions.values) {
      if (s.direction != TransferDirection.sending) continue;
      if (s.status != TransferStatus.paused &&
          s.status != TransferStatus.failed) {
        continue;
      }
      if (s.manifest.fileSize != len) continue;
      if (p.normalize(s.savePath) != normPath) continue;
      if (s.targetPeerIds.length == targetIds.length &&
          s.targetPeerIds.containsAll(targetIds)) {
        return s;
      }
    }
    return null;
  }

  /// Sends [file] to one or more selected peers as a single swarm.
  Future<void> sendFile(File file, List<PeerInfo> targets) async {
    if (_engine == null || targets.isEmpty) return;
    final resumable = _findResumableOutgoingSession(file, targets);
    if (resumable != null) {
      await resumeTransfer(resumable.manifest.transferId);
      return;
    }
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
      final resumable =
          _findResumableOutgoingSession(entries.first.file, targets);
      if (resumable != null) {
        await resumeTransfer(resumable.manifest.transferId);
        return 1;
      }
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
      _scheduleSavePendingSends();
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
    _scheduleSavePendingSends();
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
    _scheduleSavePendingSends();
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
    _scheduleSavePendingSends();
    // On Android, force a discovery rebind after cancel so the peer list
    // is immediately refreshed in the UI (avoids the "no devices visible"
    // state that can linger after a cancelled transfer).
    if (Platform.isAndroid) {
      _discovery?.rebind();
    }
    notifyListeners();
  }

  String? peerFingerprintFor(String peerId) {
    final pinned = trustedPeerFingerprints[peerId];
    if (pinned != null && pinned.isNotEmpty) return pinned;
    final peer = peers.where((p) => p.deviceId == peerId).firstOrNull;
    if (peer != null && peer.certFingerprint.isNotEmpty) {
      return peer.certFingerprint;
    }
    return null;
  }

  String get localCertFingerprint => _engine?.certFingerprint ?? '';

  String get localDeviceIdOrEmpty => _ready ? deviceId : '';
  String get localDeviceNameOrDefault => _ready ? deviceName : 'This device';

  String resolvePeerName(String peerId, [TransferSession? session]) {
    if (_ready && peerId == deviceId) {
      return deviceName;
    }
    final fromSession = session?.peerNames[peerId];
    if (fromSession != null && fromSession.isNotEmpty) {
      return fromSession;
    }
    for (final p in peers) {
      if (p.deviceId == peerId && p.deviceName.isNotEmpty) {
        return p.deviceName;
      }
    }
    return peerId.length > 8 ? 'Peer ${peerId.substring(0, 6)}' : peerId;
  }

  Future<void> _restoreInterruptedTransfers(Directory saveDir) async {
    if (_engine == null) return;
    final incomplete = await ChunkStore.scanIncompleteInDir(saveDir);
    for (final item in incomplete) {
      final session = TransferSession(
        manifest: item.manifest,
        direction: TransferDirection.receiving,
        savePath: item.savePath,
        haveBitset: item.haveBitset,
        status: TransferStatus.paused,
        userPaused: true,
      )..recalculateBytesTransferred();
      _engine!.restorePausedSession(session);
    }

    final pendingFile = await _pendingSendsFile();
    if (pendingFile != null) {
      final sends = await loadPendingSendsFromFile(pendingFile);
      for (final session in sends) {
        _engine!.restorePausedSession(session, sourceFile: File(session.savePath));
      }
    }
  }

  void setReceiveMode(bool enabled) {
    receiveModeEnabled = enabled;
    notifyListeners();
  }

  Future<void> setEncryptFileTransfers(bool enabled) async {
    encryptFileTransfers = enabled;
    await _engine?.setEncryptFileTransfers(enabled);
    if (_discovery != null) {
      _discovery!.fastPort = _engine?.advertisedFastPort ?? 0;
      unawaited(_discovery!.rebind());
    }
    unawaited(_savePrefs());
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

  /// Stops discovery, active connections, and transfer engine immediately when
  /// the OS closes the app (e.g. Android Recents swipe or window close).
  void shutdownForClose() {
    if (_disposed) return;
    _savePendingSendsSyncIfNeeded();
    _disposed = true;
    for (final conn in List.of(activePeerConnections.values)) {
      unawaited(conn.close());
    }
    activePeerConnections.clear();
    if (_wakelockHeld) {
      _wakelockHeld = false;
      try {
        WakelockPlus.disable();
      } catch (_) {}
    }
    try {
      _discovery?.sendGoodbye();
    } catch (_) {}
    try {
      _discovery?.stop();
    } catch (_) {}
    try {
      _engine?.dispose();
    } catch (_) {}
  }

  @override
  void dispose() {
    shutdownForClose();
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
    sessionNotifier.dispose();
    snippetNotifier.dispose();
    unawaited(_backgroundBridge.syncState(
      backgroundModeEnabled: false,
      hasActiveTransfers: false,
      activeCount: 0,
      summary: '',
    ));
    super.dispose();
  }
}
