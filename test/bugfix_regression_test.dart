import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:swarmdrop/core/models/peer_info.dart';
import 'package:swarmdrop/core/models/transfer_session.dart';
import 'package:swarmdrop/core/network/peer_connection.dart';
import 'package:swarmdrop/core/network/protocol.dart';
import 'package:swarmdrop/core/transfer/swarm_coordinator.dart';
import 'package:swarmdrop/core/transfer/transfer_engine.dart';
import 'package:swarmdrop/services/transfer_service.dart';

void main() {
  test('sanitizeFileName strips path traversal and invalid filenames', () {
    expect(TransferService.sanitizeFileName('../../evil.exe'), equals('evil.exe'));
    expect(TransferService.sanitizeFileName(r'C:\Windows\System32\cmd.exe'),
        equals('cmd.exe'));
    expect(TransferService.sanitizeFileName('/etc/passwd'), equals('passwd'));
    expect(TransferService.sanitizeFileName('..'), equals('received_file'));
    expect(TransferService.sanitizeFileName('.'), equals('received_file'));
    expect(TransferService.sanitizeFileName('   '), equals('received_file'));
    expect(TransferService.sanitizeFileName('my:file?.txt'),
        equals('my_file_.txt'));
  });

  test('Protocol safety: decodeChunkFrame and FrameReader reject malformed input cleanly',
      () async {
    expect(
      () => decodeChunkFrame(Uint8List.fromList([1, 2, 3])),
      throwsA(isA<ProtocolException>()),
    );

    final badLenPayload = Uint8List(8);
    ByteData.sublistView(badLenPayload).setUint32(0, 999, Endian.big);
    expect(
      () => decodeChunkFrame(badLenPayload),
      throwsA(isA<ProtocolException>()),
    );

    final reader = FrameReader();
    final errors = <Object>[];
    reader.frames.listen((_) {}, onError: errors.add);

    final badFrame = Uint8List(5);
    ByteData.sublistView(badFrame).setUint32(0, kMaxFrameSize + 1, Endian.big);
    reader.addData(badFrame);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(errors.length, equals(1));
    expect(errors.first, isA<ProtocolException>());

    // Must not throw StateError when adding data or closing after error.
    reader.addData(encodeJsonFrame({'type': MsgType.hello}));
    reader.close();
  });

  test('SwarmCoordinator deduplicates HAVE gossip and load-balances sources',
      () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final s1 = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    final s2 = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    final c1 = PeerConnection(socket: s1, remoteId: 'peer-1');
    final c2 = PeerConnection(socket: s2, remoteId: 'peer-2');

    final p1 = PeerInfo(
      deviceId: 'peer-1',
      deviceName: 'Peer 1',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: server.port,
    );
    final p2 = PeerInfo(
      deviceId: 'peer-2',
      deviceName: 'Peer 2',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: server.port,
    );

    final coordinator = SwarmCoordinator('t-swarm');
    coordinator.addPeer(p1, c1, isSeed: true, chunkCount: 5, sendPeerList: false);
    coordinator.addPeer(p2, c2, sendPeerList: false);

    // Duplicate HAVE should not throw or re-broadcast endlessly.
    coordinator.recordHaveAndBroadcast('peer-2', 0);
    coordinator.recordHaveAndBroadcast('peer-2', 0);

    // Chunk 0 is on both peer-1 and peer-2: bestSourceFor should alternate.
    final first = coordinator.bestSourceFor(0);
    final second = coordinator.bestSourceFor(0);
    expect({first, second}, equals({'peer-1', 'peer-2'}));

    coordinator.dispose();
    await s1.close();
    await s2.close();
    await server.close();
  });

  test('0-byte file transfer completes cleanly on both sender and receiver',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('swarmdrop_empty_test_');
    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();

    final emptyFile = File(p.join(dirA.path, 'empty.txt'));
    await emptyFile.writeAsBytes(const []);

    final engineA = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
    );
    final engineB = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirB.path,
      onIncomingOffer: (manifest, from) async =>
          p.join(dirB.path, manifest.fileName),
    );

    await engineA.start();
    final portB = await engineB.start();

    final peerB = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portB,
    );

    final senderDone = Completer<void>();
    final receiverDone = Completer<void>();

    engineA.sessionUpdates.listen((s) {
      if (s.status == TransferStatus.completed && !senderDone.isCompleted) {
        senderDone.complete();
      }
    });
    engineB.sessionUpdates.listen((s) {
      if (s.status == TransferStatus.completed && !receiverDone.isCompleted) {
        receiverDone.complete();
      }
    });

    await engineA.sendFile(emptyFile, [peerB]);

    await Future.wait([
      senderDone.future.timeout(const Duration(seconds: 5)),
      receiverDone.future.timeout(const Duration(seconds: 5)),
    ]);

    final received = File(p.join(dirB.path, 'empty.txt'));
    expect(await received.exists(), isTrue);
    expect(await received.length(), equals(0));

    await engineA.dispose();
    await engineB.dispose();
    await tempDir.delete(recursive: true);
  });

  test('3-node swarm transfer completes without gossip storm and supports dismissTransfer',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('swarmdrop_3node_test_');
    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();
    final dirC = Directory(p.join(tempDir.path, 'nodeC'))..createSync();

    final fileA = File(p.join(dirA.path, 'swarm.bin'));
    final data = Uint8List(4 * 1024 * 1024);
    for (int i = 0; i < data.length; i++) {
      data[i] = (i * 13) % 256;
    }
    await fileA.writeAsBytes(data);

    final engineA = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
    );
    final engineB = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirB.path,
      onIncomingOffer: (m, f) async => p.join(dirB.path, m.fileName),
    );
    final engineC = TransferEngine(
      deviceId: 'device-C',
      deviceName: 'Device C',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirC.path,
      onIncomingOffer: (m, f) async => p.join(dirC.path, m.fileName),
    );

    await engineA.start();
    final portB = await engineB.start();
    final portC = await engineC.start();

    final peerB = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portB,
    );
    final peerC = PeerInfo(
      deviceId: 'device-C',
      deviceName: 'Device C',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portC,
    );

    final doneA = Completer<void>();
    final doneB = Completer<void>();
    final doneC = Completer<void>();
    bool cWasCancelled = false;

    engineA.sessionUpdates.listen((s) {
      if (s.status == TransferStatus.completed && !doneA.isCompleted) {
        doneA.complete();
      }
    });
    engineB.sessionUpdates.listen((s) {
      if (s.status == TransferStatus.completed && !doneB.isCompleted) {
        doneB.complete();
      }
    });
    engineC.sessionUpdates.listen((s) {
      if (s.status == TransferStatus.completed && !doneC.isCompleted) {
        doneC.complete();
      }
      if (s.status == TransferStatus.cancelled) {
        cWasCancelled = true;
      }
    });

    final session = await engineA.sendFile(fileA, [peerB, peerC]);

    await Future.wait([
      doneA.future.timeout(const Duration(seconds: 15)),
      doneB.future.timeout(const Duration(seconds: 15)),
      doneC.future.timeout(const Duration(seconds: 15)),
    ]);

    expect(await File(p.join(dirB.path, 'swarm.bin')).readAsBytes(), equals(data));
    expect(await File(p.join(dirC.path, 'swarm.bin')).readAsBytes(), equals(data));

    // Dismissing on A must not cancel on C.
    engineA.dismissTransfer(session.manifest.transferId);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(cWasCancelled, isFalse);
    expect(engineC.sessionFor(session.manifest.transferId)?.status,
        equals(TransferStatus.completed));

    await engineA.dispose();
    await engineB.dispose();
    await engineC.dispose();
    await tempDir.delete(recursive: true);
  });

  test('TDD bidirectional transfer releases turn immediately on pause and resumes cleanly',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('swarmdrop_tdd_pause_test_');
    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();

    final fileA = File(p.join(dirA.path, 'a.bin'));
    final fileB = File(p.join(dirB.path, 'b.bin'));
    await fileA.writeAsBytes(Uint8List(8 * 1024 * 1024));
    await fileB.writeAsBytes(Uint8List(8 * 1024 * 1024));

    final engineA = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
      bidirectionalTurnDuration: const Duration(milliseconds: 200),
      onIncomingOffer: (m, f) async => p.join(dirA.path, 'recv_${m.fileName}'),
    );
    final engineB = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirB.path,
      bidirectionalTurnDuration: const Duration(milliseconds: 200),
      onIncomingOffer: (m, f) async => p.join(dirB.path, 'recv_${m.fileName}'),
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

    final recvADone = Completer<void>();
    final recvBDone = Completer<void>();
    final recvBStarted = Completer<void>();

    engineA.sessionUpdates.listen((s) {
      if (s.direction == TransferDirection.receiving &&
          s.status == TransferStatus.completed &&
          !recvADone.isCompleted) {
        recvADone.complete();
      }
    });
    engineB.sessionUpdates.listen((s) {
      if (s.direction == TransferDirection.receiving) {
        if (s.bytesTransferred > 0 && !recvBStarted.isCompleted) {
          recvBStarted.complete();
        }
        if (s.status == TransferStatus.completed && !recvBDone.isCompleted) {
          recvBDone.complete();
        }
      }
    });

    final sessionAB = await engineA.sendFile(fileA, [peerB]);
    await engineB.sendFile(fileB, [peerA]);

    // Wait until A->B has actively started receiving on B, then pause A->B.
    await recvBStarted.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw TimeoutException('recvBStarted timed out'),
    );
    engineA.pauseTransfer(sessionAB.manifest.transferId);

    await recvADone.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw TimeoutException('recvADone timed out'),
    );
    expect(recvBDone.isCompleted, isFalse);

    // Now resume A->B and verify it completes too.
    await engineA.resumeTransfer(sessionAB.manifest.transferId);
    await recvBDone.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw TimeoutException(
          'recvBDone timed out; A=${engineA.sessionFor(sessionAB.manifest.transferId)?.status}, B=${engineB.sessionFor(sessionAB.manifest.transferId)?.status}, B_missing=${engineB.sessionFor(sessionAB.manifest.transferId)?.missingChunks.length}'),
    );

    await engineA.dispose();
    await engineB.dispose();
    await tempDir.delete(recursive: true);
  });

  test('Pause and resume synchronize reliably from both sender and receiver sides',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('swarmdrop_pause_sync_test_');
    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();

    final fileA = File(p.join(dirA.path, 'sync.bin'));
    final data = Uint8List(24 * 1024 * 1024);
    for (int i = 0; i < data.length; i++) {
      data[i] = i % 251;
    }
    await fileA.writeAsBytes(data);

    final engineA = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
    );
    final engineB = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirB.path,
      onIncomingOffer: (m, f) async => p.join(dirB.path, m.fileName),
    );

    await engineA.start();
    final portB = await engineB.start();

    final peerB = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portB,
    );

    final bStarted = Completer<void>();
    var bPaused = Completer<void>();
    var bResumed = Completer<void>();
    var aPaused = Completer<void>();
    var aResumed = Completer<void>();
    final bCompleted = Completer<void>();

    engineA.sessionUpdates.listen((s) {
      if (s.status == TransferStatus.paused && !aPaused.isCompleted) {
        aPaused.complete();
      }
      if (s.status == TransferStatus.transferring &&
          aPaused.isCompleted &&
          !aResumed.isCompleted) {
        aResumed.complete();
      }
    });

    engineB.sessionUpdates.listen((s) {
      if (s.bytesTransferred > 0 && !bStarted.isCompleted) {
        bStarted.complete();
      }
      if (s.status == TransferStatus.paused && !bPaused.isCompleted) {
        bPaused.complete();
      }
      if (s.status == TransferStatus.transferring &&
          bPaused.isCompleted &&
          !bResumed.isCompleted) {
        bResumed.complete();
      }
      if (s.status == TransferStatus.completed && !bCompleted.isCompleted) {
        bCompleted.complete();
      }
    });

    final sessionA = await engineA.sendFile(fileA, [peerB]);
    final tId = sessionA.manifest.transferId;
    await bStarted.future.timeout(const Duration(seconds: 5));

    // 1. Sender pauses -> Receiver must reflect paused.
    engineA.pauseTransfer(tId);
    await bPaused.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw TimeoutException(
          'step1 bPaused; A=${engineA.sessionFor(tId)?.status}, B=${engineB.sessionFor(tId)?.status}'),
    );
    expect(engineB.sessionFor(tId)?.status, equals(TransferStatus.paused));

    // 2. Receiver resumes immediately -> Sender must reflect transferring.
    await engineB.resumeTransfer(tId);
    await aResumed.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw TimeoutException(
          'step2 aResumed; A=${engineA.sessionFor(tId)?.status}, B=${engineB.sessionFor(tId)?.status}'),
    );
    expect(engineA.sessionFor(tId)?.status, equals(TransferStatus.transferring));

    // 3. Receiver pauses -> Sender must reflect paused.
    aPaused = Completer<void>();
    bPaused = Completer<void>();
    bResumed = Completer<void>();
    engineB.pauseTransfer(tId);
    await aPaused.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw TimeoutException(
          'step3 aPaused; A=${engineA.sessionFor(tId)?.status}, B=${engineB.sessionFor(tId)?.status}'),
    );
    expect(engineA.sessionFor(tId)?.status, equals(TransferStatus.paused));

    // 4. Sender resumes -> Receiver must reflect transferring and finish.
    await engineA.resumeTransfer(tId);
    await bResumed.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw TimeoutException(
          'step4 bResumed; A=${engineA.sessionFor(tId)?.status}, B=${engineB.sessionFor(tId)?.status}'),
    );
    await bCompleted.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw TimeoutException(
          'step4 bCompleted; A=${engineA.sessionFor(tId)?.status}, B=${engineB.sessionFor(tId)?.status}, B_missing=${engineB.sessionFor(tId)?.missingChunks.length}'),
    );

    expect(await File(p.join(dirB.path, 'sync.bin')).readAsBytes(), equals(data));

    await engineA.dispose();
    await engineB.dispose();
    await tempDir.delete(recursive: true);
  });
}
