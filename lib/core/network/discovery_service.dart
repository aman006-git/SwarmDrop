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
  static const Duration announceInterval = Duration(seconds: 2);

  final String deviceId;
  final String deviceName;
  final DevicePlatform platform;
  final int tcpPort;

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _pruneTimer;
  Timer? _healthTimer;

  DateTime _lastReceiveTime = DateTime.now();

  final Map<String, PeerInfo> _peers = {};
  final _peersController = StreamController<List<PeerInfo>>.broadcast();

  /// Callback to check if a peer currently has an active TCP connection/pairing.
  /// Connected peers are not purged even if UDP broadcasts are temporarily missed.
  bool Function(String deviceId)? isPeerConnected;

  DiscoveryService({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.tcpPort,
  });

  /// Live list of currently-visible peers.
  Stream<List<PeerInfo>> get peerStream => _peersController.stream;
  List<PeerInfo> get peers => _peers.values.toList(growable: false);

  Future<void> start() async {
    // Cancel any existing timers to prevent duplicates on repeated calls.
    _announceTimer?.cancel();
    _pruneTimer?.cancel();
    _healthTimer?.cancel();
    await _bindSocket();
    _announceTimer = Timer.periodic(announceInterval, (_) => _announce());
    _pruneTimer =
        Timer.periodic(const Duration(seconds: 1), (_) => _pruneStale());
    // Health-check: if no UDP packet arrives for 15s, the socket may have
    // silently died (common on Android Wi-Fi power saving). Force a rebind.
    _healthTimer = Timer.periodic(const Duration(seconds: 8), (_) {
      final sinceLastReceive = DateTime.now().difference(_lastReceiveTime);
      if (sinceLastReceive.inSeconds >= 15) {
        _bindSocket();
      }
    });
    _announce(); // announce immediately on start
  }

  /// Lightweight re-bind for app lifecycle resume (e.g. returning from file picker).
  /// Re-binds the UDP socket and re-announces without touching the periodic timers.
  /// Also immediately re-emits the current peer list so the UI updates at once.
  Future<void> rebind() async {
    await _bindSocket();
    await _announce();
    _emit(); // push current peers back to UI immediately
  }

  Future<void> _bindSocket() async {
    // Close old socket first. The old socket's onDone fires, but we set
    // _socket to null first so any recursive _bindSocket() call from onDone
    // is a no-op (the new socket will already be in place).
    final old = _socket;
    _socket = null;
    try {
      old?.close();
    } catch (_) {}
    try {
      _socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
        reusePort: false,
      );
      _socket!.broadcastEnabled = true;

      _socket!.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          final dg = _socket!.receive();
          if (dg == null) return;
          _handleDatagram(dg);
        },
        onError: (_) {
          if (_socket != null) _bindSocket();
        },
        onDone: () {
          if (_socket != null) _bindSocket();
        },
        cancelOnError: false,
      );
    } catch (_) {}
  }

  void _handleDatagram(Datagram dg) {
    _lastReceiveTime = DateTime.now(); // refresh health-check heartbeat
    try {
      final msg = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
      final remoteId = msg['deviceId'] as String?;
      if (remoteId == null || remoteId == deviceId) return;

      if (msg['type'] == 'GOODBYE') {
        if (_peers.containsKey(remoteId)) {
          _peers.remove(remoteId);
          _emit(force: true);
        }
        return;
      }

      final isNew = !_peers.containsKey(remoteId);
      final peer = PeerInfo.fromJson(msg, ipOverride: dg.address.address);
      peer.lastSeen = DateTime.now(); // always refresh
      _peers[peer.deviceId] = peer;
      _emit(force: isNew);
    } catch (_) {
      // Ignore malformed / foreign broadcast traffic on this port.
    }
  }

  void refreshPeer(String devId) {
    final peer = _peers[devId];
    if (peer != null) {
      peer.lastSeen = DateTime.now();
      _emit();
    }
  }

  void addKnownPeer(PeerInfo peer) {
    final isNew = !_peers.containsKey(peer.deviceId);
    peer.lastSeen = DateTime.now();
    _peers[peer.deviceId] = peer;
    _emit(force: isNew);
  }

  List<String> _cachedSubnetBroadcasts = [];
  DateTime _lastBroadcastCacheTime = DateTime.fromMillisecondsSinceEpoch(0);

  Future<List<String>> _getSubnetBroadcasts() async {
    final now = DateTime.now();
    if (_cachedSubnetBroadcasts.isNotEmpty &&
        now.difference(_lastBroadcastCacheTime).inSeconds < 30) {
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
      final payload = utf8.encode(jsonEncode({
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform.name,
        'tcpPort': tcpPort,
      }));

      _socket?.send(payload, InternetAddress('255.255.255.255'), discoveryPort);

      final broadcasts = await _getSubnetBroadcasts();
      for (final broadcastIp in broadcasts) {
        try {
          _socket?.send(payload, InternetAddress(broadcastIp), discoveryPort);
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
  }

  DateTime _lastEmitTime = DateTime.fromMillisecondsSinceEpoch(0);

  void _emit({bool force = false}) {
    final now = DateTime.now();
    if (force || now.difference(_lastEmitTime).inMilliseconds >= 1500) {
      _lastEmitTime = now;
      _peersController.add(peers);
    }
  }

  Future<void> stop() async {
    try {
      final payload = utf8.encode(jsonEncode({
        'type': 'GOODBYE',
        'deviceId': deviceId,
      }));
      _socket?.send(payload, InternetAddress('255.255.255.255'), discoveryPort);
      final broadcasts = await _getSubnetBroadcasts();
      for (final broadcastIp in broadcasts) {
        try {
          _socket?.send(payload, InternetAddress(broadcastIp), discoveryPort);
        } catch (_) {}
      }
    } catch (_) {}

    _announceTimer?.cancel();
    _pruneTimer?.cancel();
    _healthTimer?.cancel();
    _socket?.close();
    await _peersController.close();
  }
}
