// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:swarmdrop/core/models/peer_info.dart';
import 'package:swarmdrop/core/models/transfer_session.dart';
import 'package:swarmdrop/core/transfer/transfer_engine.dart';

void main() {
  test('Simultaneous bidirectional transfer between two engines with interleaved progress', () async {
    final tempDir = await Directory.systemTemp.createTemp('swarmdrop_bidi_test_');

    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();

    // Create 16MB test files (4 chunks of 4MB each or adaptive)
    final fileA = File(p.join(dirA.path, 'fileA.bin'));
    final fileB = File(p.join(dirB.path, 'fileB.bin'));
    final data16MbA = Uint8List(16 * 1024 * 1024);
    final data16MbB = Uint8List(16 * 1024 * 1024);
    for (int i = 0; i < data16MbA.length; i++) {
      data16MbA[i] = (i * 3) % 256;
      data16MbB[i] = (i * 7 + 11) % 256;
    }
    await fileA.writeAsBytes(data16MbA);
    await fileB.writeAsBytes(data16MbB);

    late TransferEngine engineA;
    late TransferEngine engineB;

    engineA = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
      bidirectionalTurnDuration: const Duration(milliseconds: 250),
      onIncomingOffer: (manifest, from) async {
        return p.join(dirA.path, 'received_${manifest.fileName}');
      },
    );

    engineB = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirB.path,
      bidirectionalTurnDuration: const Duration(milliseconds: 250),
      onIncomingOffer: (manifest, from) async {
        return p.join(dirB.path, 'received_${manifest.fileName}');
      },
    );

    final portA = await engineA.start();
    final portB = await engineB.start();

    final peerA = PeerInfo(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portA,
    );

    final peerB = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portB,
    );

    final completedA = Completer<void>();
    final completedB = Completer<void>();

    final timestampsAtoB = <DateTime>[];
    final timestampsBtoA = <DateTime>[];

    engineA.sessionUpdates.listen((session) {
      if (session.direction == TransferDirection.sending) {
        if (session.bytesTransferred > 0) {
          timestampsAtoB.add(DateTime.now());
        }
      } else {
        if (session.bytesTransferred > 0) {
          timestampsBtoA.add(DateTime.now());
        }
        if (session.status == TransferStatus.completed && !completedA.isCompleted) {
          completedA.complete();
        }
      }
    });

    engineB.sessionUpdates.listen((session) {
      if (session.direction == TransferDirection.receiving) {
        if (session.status == TransferStatus.completed && !completedB.isCompleted) {
          completedB.complete();
        }
      }
    });

    // Start transfer from A to B
    print('Starting transfer A -> B');
    await engineA.sendFile(fileA, [peerB]);

    // Start transfer from B to A simultaneously
    await Future.delayed(const Duration(milliseconds: 5));
    print('Starting transfer B -> A');
    await engineB.sendFile(fileB, [peerA]);

    await Future.wait([
      completedA.future.timeout(const Duration(seconds: 30)),
      completedB.future.timeout(const Duration(seconds: 30)),
    ]);

    print('Both transfers finished!');
    print('A->B chunk events: ${timestampsAtoB.length}, B->A chunk events: ${timestampsBtoA.length}');

    // Verify transfers overlapped in time rather than running sequentially
    expect(timestampsAtoB.isNotEmpty, isTrue);
    expect(timestampsBtoA.isNotEmpty, isTrue);
    expect(timestampsBtoA.first.isBefore(timestampsAtoB.last), isTrue);
    expect(timestampsAtoB.first.isBefore(timestampsBtoA.last), isTrue);

    // Verify received file contents match
    final receivedOnA = File(p.join(dirA.path, 'received_fileB.bin'));
    final receivedOnB = File(p.join(dirB.path, 'received_fileA.bin'));

    expect(await receivedOnA.exists(), isTrue);
    expect(await receivedOnB.exists(), isTrue);
    expect(await receivedOnA.length(), equals(16 * 1024 * 1024));
    expect(await receivedOnB.length(), equals(16 * 1024 * 1024));

    final bytesA = await receivedOnA.readAsBytes();
    final bytesB = await receivedOnB.readAsBytes();
    expect(bytesA, equals(data16MbB));
    expect(bytesB, equals(data16MbA));

    await engineA.dispose();
    await engineB.dispose();
    await tempDir.delete(recursive: true);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('Mid-transfer reverse transfer: Starting B->A while A->B is actively transferring', () async {
    final tempDir = await Directory.systemTemp.createTemp('swarmdrop_mid_bidi_test_');

    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();

    final fileA = File(p.join(dirA.path, 'fileA.bin'));
    final fileB = File(p.join(dirB.path, 'fileB.bin'));
    final dataA = Uint8List(24 * 1024 * 1024);
    final dataB = Uint8List(24 * 1024 * 1024);
    for (int i = 0; i < dataA.length; i++) {
      dataA[i] = (i * 5) % 256;
      dataB[i] = (i * 11 + 3) % 256;
    }
    await fileA.writeAsBytes(dataA);
    await fileB.writeAsBytes(dataB);

    late TransferEngine engineA;
    late TransferEngine engineB;

    engineA = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
      bidirectionalTurnDuration: const Duration(milliseconds: 250),
      onIncomingOffer: (manifest, from) async {
        return p.join(dirA.path, 'received_${manifest.fileName}');
      },
    );

    engineB = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirB.path,
      bidirectionalTurnDuration: const Duration(milliseconds: 250),
      onIncomingOffer: (manifest, from) async {
        return p.join(dirB.path, 'received_${manifest.fileName}');
      },
    );

    final portA = await engineA.start();
    final portB = await engineB.start();

    final peerA = PeerInfo(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portA,
    );

    final peerB = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portB,
    );

    final completedAtoB = Completer<void>();
    final completedBtoA = Completer<void>();

    final atoBEvents = <int>[];
    final btoAEvents = <int>[];
    bool reverseStarted = false;

    engineB.sessionUpdates.listen((session) async {
      if (session.direction == TransferDirection.receiving) {
        atoBEvents.add(session.bytesTransferred);
        if (!reverseStarted && session.bytesTransferred >= 4 * 1024 * 1024) {
          reverseStarted = true;
          print('Mid-transfer trigger: A->B transferred ${session.bytesTransferred} bytes. Starting B->A now!');
          await engineB.sendFile(fileB, [peerA]);
        }
        if (session.status == TransferStatus.completed && !completedAtoB.isCompleted) {
          completedAtoB.complete();
        }
      }
    });

    engineA.sessionUpdates.listen((session) {
      if (session.direction == TransferDirection.receiving) {
        btoAEvents.add(session.bytesTransferred);
        if (session.status == TransferStatus.completed && !completedBtoA.isCompleted) {
          completedBtoA.complete();
        }
      }
    });

    print('Starting initial transfer A -> B');
    await engineA.sendFile(fileA, [peerB]);

    await Future.wait([
      completedAtoB.future.timeout(const Duration(seconds: 30)),
      completedBtoA.future.timeout(const Duration(seconds: 30)),
    ]);

    print('Both mid-transfer transfers completed!');
    print('A->B event count: ${atoBEvents.length}, B->A event count: ${btoAEvents.length}');

    final receivedOnA = File(p.join(dirA.path, 'received_fileB.bin'));
    final receivedOnB = File(p.join(dirB.path, 'received_fileA.bin'));

    expect(await receivedOnA.exists(), isTrue);
    expect(await receivedOnB.exists(), isTrue);
    expect(await receivedOnA.length(), equals(dataB.length));
    expect(await receivedOnB.length(), equals(dataA.length));

    await engineA.dispose();
    await engineB.dispose();
    await tempDir.delete(recursive: true);
  }, timeout: const Timeout(Duration(seconds: 40)));
}
