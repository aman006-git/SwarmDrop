import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/peer_info.dart';

/// Finds other SwarmDrop instances on the same LAN/Wi-Fi segment via UDP
/// broadcast — no central server, no pairing code, no manual IP entry.
///
/// Every device periodically broadcasts an ANNOUNCE packet containing its
/// identity and the TCP port its [PeerConnectionServer] is listening on.
/// Anyone listening on the same port picks it up and adds/refreshes an
/// entry in [peers]. Entries are pruned once they go stale (no announce
/// for 8s), so the device list self-heals if a peer leaves the network.
class DiscoveryService {
  static const int discoveryPort = 51820;
  static const Duration announceInterval = Duration(milliseconds: 1000);

  final String deviceId;
  String deviceName;
  final DevicePlatform platform;
  final int tcpPort;
  int fastPort;
  final String certFingerprint;

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _pruneTimer;
  bool _stopped = false;
  Future<void>? _bindingFuture;

  final Map<String, PeerInfo> _peers = {};
  final _peersController = StreamController<List<PeerInfo>>.broadcast();

  /// Recent peer IPs remembered for continuous probing even if broadcasts drop.
  final Map<String, DateTime> _recentPeerIps = {};

  /// Callback to check if a peer currently has an active TCP connection/pairing.
  /// Connected peers are not purged even if UDP broadcasts are temporarily missed.
  bool Function(String deviceId)? isPeerConnected;

  DiscoveryService({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.tcpPort,
    this.fastPort = 0,
    this.certFingerprint = '',
  });

  /// Live list of currently-visible peers.
  Stream<List<PeerInfo>> get peerStream => _peersController.stream;
  List<PeerInfo> get peers => _peers.values.toList(growable: false);

  Future<void> start() async {
    _stopped = false;
    // Cancel any existing timers to prevent duplicates on repeated calls.
    _announceTimer?.cancel();
    _pruneTimer?.cancel();
    await _bindSocket();
    if (_stopped) return;
    _announceTimer = Timer.periodic(announceInterval, (_) => _announce());
    _pruneTimer =
        Timer.periodic(const Duration(seconds: 1), (_) => _pruneStale());
    _announce(); // announce immediately on start
  }

  /// Lightweight re-bind for app lifecycle resume (e.g. returning from file picker).
  /// Re-binds the UDP socket and re-announces without touching the periodic timers.
  /// Also immediately re-emits the current peer list so the UI updates at once.
  Future<void> rebind() async {
    if (_stopped) return;
    await _bindSocket();
    if (_stopped) return;
    await _announce();
    _emit(force: true); // push current peers back to UI immediately
  }

  Future<void> _bindSocket() {
    if (_stopped) return Future.value();
    final inflight = _bindingFuture;
    if (inflight != null) return inflight;
    final future = _bindSocketImpl().whenComplete(() {
      _bindingFuture = null;
    });
    _bindingFuture = future;
    return future;
  }

  Future<void> _bindSocketImpl() async {
    if (_stopped) return;
    final old = _socket;
    _socket = null;
    try {
      old?.close();
    } catch (_) {}
    try {
      final s = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
        reusePort: false,
      );
      if (_stopped) {
        s.close();
        return;
      }
      s.broadcastEnabled = true;

      s.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          final dg = s.receive();
          if (dg == null) return;
          _handleDatagram(dg);
        },
        onError: (_) {
          if (!_stopped && _socket == s) _bindSocket();
        },
        onDone: () {
          if (!_stopped && _socket == s) _bindSocket();
        },
        cancelOnError: false,
      );
      _socket = s;
    } catch (_) {}
  }

  void _handleDatagram(Datagram dg) {
    try {
      final msg = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
      final remoteId = msg['deviceId'] as String?;
      if (remoteId == null || remoteId == deviceId) return;

      if (msg['type'] == 'GOODBYE') {
        if (_peers.containsKey(remoteId)) {
          _peers.remove(remoteId);
          _emit(force: true);
        }
        _recentPeerIps.remove(dg.address.address);
        return;
      }

      final isNew = !_peers.containsKey(remoteId);
      final peer = PeerInfo.fromJson(msg, ipOverride: dg.address.address);
      peer.lastSeen = DateTime.now(); // always refresh
      _peers[peer.deviceId] = peer;
      _recentPeerIps[dg.address.address] = DateTime.now();

      // If this peer was newly discovered, immediately send a direct unicast announcement
      // back so two-way discovery happens instantaneously without waiting for next timer tick.
      if (isNew) {
        _sendDirectAnnounce(dg.address.address);
      }

      _emit(force: isNew);
    } catch (_) {
      // Ignore malformed / foreign broadcast traffic on this port.
    }
  }

  Map<String, dynamic> _announceBody() => {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform.name,
        'tcpPort': tcpPort,
        if (fastPort > 0) 'fastPort': fastPort,
        if (certFingerprint.isNotEmpty) 'certFp': certFingerprint,
      };

  void _sendDirectAnnounce(String targetIp) {
    try {
      final payload = utf8.encode(jsonEncode(_announceBody()));
      _socket?.send(payload, InternetAddress(targetIp), discoveryPort);
    } catch (_) {}
  }

  void refreshPeer(String devId) {
    final peer = _peers[devId];
    if (peer != null) {
      peer.lastSeen = DateTime.now();
      _recentPeerIps[peer.ip] = DateTime.now();
      _emit();
    }
  }

  /// Updates the cached display name for an already-discovered peer.
  void updatePeerName(String devId, String newName) {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    final peer = _peers[devId];
    if (peer != null && peer.deviceName != trimmed) {
      _peers[devId] = PeerInfo(
        deviceId: peer.deviceId,
        deviceName: trimmed,
        platform: peer.platform,
        ip: peer.ip,
        tcpPort: peer.tcpPort,
        fastPort: peer.fastPort,
        certFingerprint: peer.certFingerprint,
        lastSeen: DateTime.now(),
      );
      _emit(force: true);
    }
  }

  /// Updates the local device name and immediately re-announces on the LAN.
  Future<void> updateLocalDeviceName(String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty || trimmed == deviceName) return;
    deviceName = trimmed;
    await rebind();
  }

  void addKnownPeer(PeerInfo peer) {
    final existing = _peers[peer.deviceId];
    final isNew = existing == null;
    final validPort = (peer.tcpPort > 0 && peer.tcpPort != discoveryPort)
        ? peer.tcpPort
        : (existing?.tcpPort ?? (tcpPort > 0 ? tcpPort : 51821));
    final updated = PeerInfo(
      deviceId: peer.deviceId,
      deviceName: peer.deviceName.isNotEmpty ? peer.deviceName : (existing?.deviceName ?? 'Peer'),
      platform: peer.platform != DevicePlatform.unknown ? peer.platform : (existing?.platform ?? DevicePlatform.unknown),
      ip: peer.ip.isNotEmpty ? peer.ip : (existing?.ip ?? ''),
      tcpPort: validPort,
      fastPort: peer.fastPort > 0
          ? peer.fastPort
          : (existing?.fastPort ?? 0),
      certFingerprint: peer.certFingerprint.isNotEmpty
          ? peer.certFingerprint
          : (existing?.certFingerprint ?? ''),
      lastSeen: DateTime.now(),
    );
    _peers[peer.deviceId] = updated;
    if (updated.ip.isNotEmpty) {
      _recentPeerIps[updated.ip] = DateTime.now();
    }
    _emit(force: isNew);
  }

  List<String> _cachedSubnetBroadcasts = [];
  DateTime _lastBroadcastCacheTime = DateTime.fromMillisecondsSinceEpoch(0);

  Future<List<String>> _getSubnetBroadcasts() async {
    final now = DateTime.now();
    if (_cachedSubnetBroadcasts.isNotEmpty &&
        now.difference(_lastBroadcastCacheTime).inSeconds < 5) {
      return _cachedSubnetBroadcasts;
    }
    try {
      final list = <String>[];
      final interfaces =
          await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final interface in interfaces) {
        for (final addr in interface.addresses) {
          if (addr.isLoopback) continue;
          final parts = addr.address.split('.');
          if (parts.length == 4) {
            list.add('${parts[0]}.${parts[1]}.${parts[2]}.255');
          }
        }
      }
      _cachedSubnetBroadcasts = list;
      _lastBroadcastCacheTime = now;
      return list;
    } catch (_) {
      return _cachedSubnetBroadcasts;
    }
  }

  Future<void> _announce() async {
    if (_socket == null) {
      await _bindSocket();
    }
    if (_socket == null) return;

    try {
      final payload = utf8.encode(jsonEncode(_announceBody()));

      // 1. Global broadcast
      _socket?.send(payload, InternetAddress('255.255.255.255'), discoveryPort);

      // 2. Subnet-directed broadcasts
      final broadcasts = await _getSubnetBroadcasts();
      for (final broadcastIp in broadcasts) {
        try {
          _socket?.send(payload, InternetAddress(broadcastIp), discoveryPort);
        } catch (_) {}
      }

      // 3. Direct unicast announcements to current peers & recently seen IPs
      final now = DateTime.now();
      final targets = <String>{
        ..._peers.values.map((p) => p.ip).where((ip) => ip.isNotEmpty),
        ..._recentPeerIps.entries
            .where((e) => e.key.isNotEmpty && now.difference(e.value).inSeconds < 60)
            .map((e) => e.key),
      };

      for (final targetIp in targets) {
        try {
          _socket?.send(payload, InternetAddress(targetIp), discoveryPort);
        } catch (_) {}
      }
    } catch (_) {
      // Ignore socket errors if network interface drops or is temporarily unavailable
    }
  }

  void _pruneStale() {
    final before = _peers.length;
    _peers.removeWhere((id, p) => p.isStale && !(isPeerConnected?.call(id) ?? false));
    if (_peers.length != before) _emit(force: true);

    // Clean up older recent peer IPs (> 60s)
    final now = DateTime.now();
    _recentPeerIps.removeWhere((ip, seen) => now.difference(seen).inSeconds > 60);
  }

  DateTime _lastEmitTime = DateTime.fromMillisecondsSinceEpoch(0);

  void _emit({bool force = false}) {
    if (_peersController.isClosed) return;
    final now = DateTime.now();
    if (force || now.difference(_lastEmitTime).inMilliseconds >= 800) {
      _lastEmitTime = now;
      if (!_peersController.isClosed) {
        _peersController.add(peers);
      }
    }
  }

  /// Sends a rapid burst of GOODBYE packets to instantly notify all peers
  /// upon disconnect or app backgrounding/exit without waiting for stale timeout.
  Future<void> sendGoodbye() async {
    try {
      final payload = utf8.encode(jsonEncode({
        'type': 'GOODBYE',
        'deviceId': deviceId,
      }));
      final broadcasts = await _getSubnetBroadcasts();
      final knownIps = {
        ..._peers.values.map((p) => p.ip),
        ..._recentPeerIps.keys,
      };

      for (int i = 0; i < 3; i++) {
        try {
          _socket?.send(payload, InternetAddress('255.255.255.255'), discoveryPort);
        } catch (_) {}
        for (final broadcastIp in broadcasts) {
          try {
            _socket?.send(payload, InternetAddress(broadcastIp), discoveryPort);
          } catch (_) {}
        }
        for (final ip in knownIps) {
          try {
            _socket?.send(payload, InternetAddress(ip), discoveryPort);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<void> stop() async {
    _stopped = true;
    await sendGoodbye();
    _announceTimer?.cancel();
    _pruneTimer?.cancel();
    _socket?.close();
    _socket = null;
    if (!_peersController.isClosed) {
      await _peersController.close();
    }
  }
}
