import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:swarmdrop/core/models/peer_info.dart';
import 'package:swarmdrop/core/network/peer_connection.dart';
import 'package:swarmdrop/core/transfer/swarm_coordinator.dart';

void main() {
  group('SwarmCoordinator Seed Registration Tests', () {
    test('addPeer with isSeed registers all chunk indices', () async {
      final coordinator = SwarmCoordinator('t-123');

      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
      final conn = PeerConnection(socket: socket, remoteId: 'seed-1');

      final seedInfo = PeerInfo(
        deviceId: 'seed-1',
        deviceName: 'Sender Device',
        platform: DevicePlatform.windows,
        ip: '127.0.0.1',
        tcpPort: server.port,
      );

      // Register seed node holding 50 chunks
      coordinator.addPeer(seedInfo, conn, isSeed: true, chunkCount: 50);

      expect(coordinator.bestSourceFor(0), equals('seed-1'));
      expect(coordinator.bestSourceFor(49), equals('seed-1'));
      expect(coordinator.bestSourceFor(50), isNull);

      coordinator.dispose();
      await socket.close();
      await server.close();
    });
  });
}
