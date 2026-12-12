import '../models/peer_info.dart';
import '../network/peer_connection.dart';
import '../network/protocol.dart';

/// This is the "true multicasting" piece.
///
/// Without a coordinator, N receiving devices would each pull the whole
/// file independently from the sender, so total upload demand on the
/// sender's Wi-Fi link scales with N (the classic router bottleneck for
/// "send to everyone" transfers).
///
/// With it: every node (sender AND every receiver) gossips a HAVE message
/// the instant it finishes verifying a chunk, and the coordinator relays
/// each node's address/port to the others (peer exchange) the moment they
/// join. Receivers open direct connections to each other and pull chunks
/// from whichever node already has them — sender included, but not
/// exclusively. As more nodes gain chunks, aggregate swarm throughput
/// rises instead of staying capped at the sender's single uplink.
class SwarmCoordinator {
  final String transferId;

  /// deviceId -> live connection for every node in this transfer's swarm
  /// (the original sender, plus every receiver that has joined).
  final Map<String, PeerConnection> _connections = {};

  /// deviceId -> chunk indices that node has confirmed.
  final Map<String, Set<int>> _peerHave = {};

  final Map<String, PeerInfo> _peerInfo = {};
  int _rrCursor = 0;

  SwarmCoordinator(this.transferId);

  void addPeer(
    PeerInfo info,
    PeerConnection conn, {
    bool isSeed = false,
    int chunkCount = 0,
    bool sendPeerList = true,
  }) {
    _connections[info.deviceId] = conn;
    _peerInfo[info.deviceId] = info;
    if (isSeed && chunkCount > 0) {
      _peerHave[info.deviceId] = {for (int i = 0; i < chunkCount; i++) i};
    } else {
      _peerHave.putIfAbsent(info.deviceId, () => <int>{});
    }

    if (sendPeerList) {
      sendPeerListTo(info.deviceId);
    }
  }

  /// Sends the current list of other swarm peers to [targetDeviceId].
  void sendPeerListTo(String targetDeviceId) {
    final conn = _connections[targetDeviceId];
    if (conn == null) return;
    final others = _peerInfo.values
        .where((p) => p.deviceId != targetDeviceId)
        .map((p) => p.toJson())
        .toList();
    if (others.isEmpty) return;
    conn.sendJson({
      'type': MsgType.peerList,
      'transferId': transferId,
      'peers': others,
    });
  }

  /// Broadcasts the current peer list to every connected member so earlier
  /// peers learn about newly joined receivers.
  void broadcastPeerLists() {
    for (final id in List.of(_connections.keys)) {
      sendPeerListTo(id);
    }
  }

  PeerInfo? peerInfoFor(String deviceId) => _peerInfo[deviceId];

  void removePeer(String deviceId) {
    _connections.remove(deviceId);
    _peerInfo.remove(deviceId);
    _peerHave.remove(deviceId);
  }

  void removeConnection(PeerConnection conn) {
    String? devIdToRemove;
    for (final entry in _connections.entries) {
      if (entry.value == conn) {
        devIdToRemove = entry.key;
        break;
      }
    }
    if (devIdToRemove != null) {
      removePeer(devIdToRemove);
    }
  }

  /// Records that [deviceId] now has [chunkIndex] and fans the news out to
  /// every other connected node so they can request it directly from
  /// [deviceId] instead of queueing behind the original sender.
  ///
  /// Deduplicates already-known chunks so gossip never loops infinitely.
  void recordHaveAndBroadcast(
    String deviceId,
    int chunkIndex, {
    String? excludeId,
    String? fromPeerId,
  }) {
    final added =
        _peerHave.putIfAbsent(deviceId, () => <int>{}).add(chunkIndex);
    if (!added) return;
    for (final entry in _connections.entries) {
      if (entry.key == deviceId ||
          entry.key == excludeId ||
          entry.key == fromPeerId) {
        continue;
      }
      entry.value.sendJson({
        'type': MsgType.have,
        'transferId': transferId,
        'deviceId': deviceId,
        'chunkIndex': chunkIndex,
      });
    }
  }

  void recordBitfield(String deviceId, List<int> indices) {
    _peerHave[deviceId] = indices.toSet();
  }

  /// Best node to ask for [chunkIndex] right now: round-robins across
  /// connected peers that already have it (spreads load / enables swarming);
  /// falls back to null if nobody visible does yet.
  String? bestSourceFor(int chunkIndex, {String? excludeId}) {
    final candidates = <String>[];
    for (final entry in _peerHave.entries) {
      if (entry.key == excludeId) continue;
      if (!_connections.containsKey(entry.key)) continue;
      if (entry.value.contains(chunkIndex)) {
        candidates.add(entry.key);
      }
    }
    if (candidates.isEmpty) return null;
    final chosen = candidates[_rrCursor % candidates.length];
    _rrCursor++;
    return chosen;
  }

  PeerConnection? connectionFor(String deviceId) => _connections[deviceId];

  /// Device IDs with an active connection in this swarm.
  Iterable<String> get connectedPeerIds => _connections.keys;

  /// Known [PeerInfo] entries for nodes in this swarm.
  Iterable<PeerInfo> get peerInfos => _peerInfo.values;

  /// All live connections in this swarm — used for broadcasting cancel frames.
  Iterable<PeerConnection> get allConnections => _connections.values;

  int get swarmSize => _connections.length;

  void dispose() {
    for (final c in _connections.values) {
      c.close();
    }
    _connections.clear();
    _peerHave.clear();
    _peerInfo.clear();
  }
}
