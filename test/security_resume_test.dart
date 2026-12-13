import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:swarmdrop/core/models/peer_info.dart';
import 'package:swarmdrop/core/models/transfer_session.dart';
import 'package:swarmdrop/core/network/peer_connection.dart';
import 'package:swarmdrop/core/network/tls_identity.dart';
import 'package:swarmdrop/core/storage/chunk_store.dart';
import 'package:swarmdrop/core/transfer/transfer_engine.dart';
import 'package:swarmdrop/services/transfer_service.dart';

void main() {
  test('TlsIdentity persists stable fingerprint and PeerConnection enforces pinning',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('swarmdrop_tls_pin_test_');
    final id1 = await TlsIdentity.loadOrCreate(tempDir, commonName: 'peer-1');
    final id1Reloaded =
        await TlsIdentity.loadOrCreate(tempDir, commonName: 'peer-1');

    expect(id1.fingerprint.length, equals(64));
    expect(id1Reloaded.fingerprint, equals(id1.fingerprint));

    final server = PeerConnectionServer();
    final port = await server.start(preferredPort: 0, tlsIdentity: id1);
    final acceptedConn = Completer<PeerConnection>();
    final sub = server.incomingConnections.listen((c) {
      if (!acceptedConn.isCompleted) acceptedConn.complete(c);
    });

    // Valid pinned fingerprint succeeds over TLS
    final client = await PeerConnection.connect(
      '127.0.0.1',
      port,
      remoteId: 'peer-1',
      expectedFingerprint: id1.fingerprint,
    );
    expect(client.isEncrypted, isTrue);
    expect(client.peerFingerprint, equals(id1.fingerprint));
    final serverConn = await acceptedConn.future.timeout(const Duration(seconds: 5));
    expect(serverConn.isEncrypted, isTrue);
    await client.close();
    await serverConn.close();

    // Mismatched fingerprint is rejected during TLS handshake
    await expectLater(
      PeerConnection.connect(
        '127.0.0.1',
        port,
        remoteId: 'peer-1',
        expectedFingerprint: '0' * 64,
      ),
      throwsA(isA<HandshakeException>()),
    );

    await sub.cancel();
    await server.stop();
    await tempDir.delete(recursive: true);
  });

  test('Resumable cross-restart transfer restores and completes after both engines restart',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('swarmdrop_restart_resume_');
    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();
    final pendingFile = File(p.join(tempDir.path, 'pending_sends.json'));

    final payload = Uint8List(4 * 1024 * 1024);
    for (int i = 0; i < payload.length; i++) {
      payload[i] = (i * 7 + 3) % 251;
    }
    final srcFile = File(p.join(dirA.path, 'Photos', 'trip.bin'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(payload);

    final idA = await TlsIdentity.generate(commonName: 'device-A');
    final idB = await TlsIdentity.generate(commonName: 'device-B');

    // ── Phase 1: Start transfer, pause mid-way, simulate full app exit ──────
    final engineA1 = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
      tlsIdentity: idA,
    );
    final engineB1 = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.android,
      defaultSaveDir: dirB.path,
      tlsIdentity: idB,
      onIncomingOffer: (m, f) async {
        final out = p.join(dirB.path, m.relativePath.isNotEmpty ? m.relativePath : m.fileName);
        Directory(p.dirname(out)).createSync(recursive: true);
        return out;
      },
    );

    await engineA1.start();
    final portB1 = await engineB1.start();

    final peerB1 = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.android,
      ip: '127.0.0.1',
      tcpPort: portB1,
      certFingerprint: idB.fingerprint,
    );

    final bGotChunk = Completer<void>();
    final bPaused = Completer<void>();
    engineB1.sessionUpdates.listen((s) {
      if (s.bytesTransferred > 0 && !bGotChunk.isCompleted) {
        bGotChunk.complete();
      }
      if (s.status == TransferStatus.paused && !bPaused.isCompleted) {
        bPaused.complete();
      }
    });

    final s1 = await engineA1.sendFile(
      srcFile,
      [peerB1],
      relativePath: 'Photos/trip.bin',
    );
    final tId = s1.manifest.transferId;

    await bGotChunk.future.timeout(const Duration(seconds: 5));
    engineA1.pauseTransfer(tId);
    await bPaused.future.timeout(const Duration(seconds: 5));

    // Persist outgoing session metadata & tear down both engines completely.
    await TransferService.savePendingSendsToFile(
        pendingFile, [engineA1.sessionFor(tId)!]);
    await engineA1.dispose();
    await engineB1.dispose();

    // ── Phase 2: Fresh engine instances restore from disk and finish ────────
    final scanned = await ChunkStore.scanIncompleteInDir(dirB);
    expect(scanned.length, equals(1));
    expect(scanned.first.manifest.transferId, equals(tId));
    expect(scanned.first.manifest.relativePath, equals('Photos/trip.bin'));
    expect(scanned.first.haveBitset.contains(1), isTrue);
    expect(scanned.first.haveBitset.contains(0), isTrue);

    final restoredSends =
        await TransferService.loadPendingSendsFromFile(pendingFile);
    expect(restoredSends.length, equals(1));
    expect(restoredSends.first.manifest.transferId, equals(tId));

    final engineA2 = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
      tlsIdentity: idA,
    );
    final engineB2 = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.android,
      defaultSaveDir: dirB.path,
      tlsIdentity: idB,
      onIncomingOffer: (m, f) async => p.join(dirB.path, m.fileName),
    );

    final portA2 = await engineA2.start();
    await engineB2.start();

    final restoredRecv = TransferSession(
      manifest: scanned.first.manifest,
      direction: TransferDirection.receiving,
      savePath: scanned.first.savePath,
      haveBitset: scanned.first.haveBitset,
      status: TransferStatus.paused,
      userPaused: true,
    )..recalculateBytesTransferred();
    engineB2.restorePausedSession(restoredRecv);
    engineA2.restorePausedSession(restoredSends.first, sourceFile: srcFile);

    final bCompleted = Completer<void>();
    engineB2.sessionUpdates.listen((s) {
      if (s.manifest.transferId == tId &&
          s.status == TransferStatus.completed &&
          !bCompleted.isCompleted) {
        bCompleted.complete();
      }
    });

    // Receiver reconnects to restarted sender & resumes over TLS
    final peerA2 = PeerInfo(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portA2,
      certFingerprint: idA.fingerprint,
    );
    await engineB2.reconnectReceiverToSender(tId, peerA2);
    await engineB2.resumeTransfer(tId);

    await bCompleted.future.timeout(const Duration(seconds: 10));

    final destFile = File(p.join(dirB.path, 'Photos', 'trip.bin'));
    expect(destFile.existsSync(), isTrue);
    expect(await destFile.readAsBytes(), equals(payload));

    await engineA2.dispose();
    await engineB2.dispose();
    await tempDir.delete(recursive: true);
  });

  test('Re-sending the same file with a new transferId migrates and resumes paused chunks',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('swarmdrop_repick_resume_');
    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();

    final payload = Uint8List(8 * 1024 * 1024);
    for (int i = 0; i < payload.length; i++) {
      payload[i] = (i * 11 + 5) % 251;
    }
    final srcFile = File(p.join(dirA.path, 'video.bin'))
      ..writeAsBytesSync(payload);

    final idA = await TlsIdentity.generate(commonName: 'device-A');
    final idB = await TlsIdentity.generate(commonName: 'device-B');

    final engineA = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
      tlsIdentity: idA,
    );
    int offerDialogCount = 0;
    final engineB = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.android,
      defaultSaveDir: dirB.path,
      tlsIdentity: idB,
      onIncomingOffer: (m, f) async {
        offerDialogCount++;
        return p.join(dirB.path, m.fileName);
      },
    );

    await engineA.start();
    final portB = await engineB.start();
    final peerB = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.android,
      ip: '127.0.0.1',
      tcpPort: portB,
      certFingerprint: idB.fingerprint,
    );

    final bGotChunk = Completer<void>();
    final bPaused = Completer<void>();
    engineB.sessionUpdates.listen((s) {
      if (s.bytesTransferred > 0 && !bGotChunk.isCompleted) {
        bGotChunk.complete();
      }
      if (s.status == TransferStatus.paused && !bPaused.isCompleted) {
        bPaused.complete();
      }
    });

    final firstSession = await engineA.sendFile(srcFile, [peerB]);
    await bGotChunk.future.timeout(const Duration(seconds: 5));
    engineA.pauseTransfer(firstSession.manifest.transferId);
    await bPaused.future.timeout(const Duration(seconds: 5));
    final savedBytes =
        engineB.sessionFor(firstSession.manifest.transferId)!.bytesTransferred;
    expect(savedBytes, greaterThan(0));

    // Start a brand-new transfer with the same file (generating a new transferId)
    final bCompleted = Completer<void>();
    String? newId;
    final sub = engineB.sessionUpdates.listen((s) {
      if (s.manifest.transferId == newId &&
          s.status == TransferStatus.completed &&
          !bCompleted.isCompleted) {
        bCompleted.complete();
      }
    });

    final secondSession = await engineA.sendFile(srcFile, [peerB]);
    newId = secondSession.manifest.transferId;
    expect(newId, isNot(equals(firstSession.manifest.transferId)));

    await bCompleted.future.timeout(const Duration(seconds: 10));

    // Must resume silently into the existing video.bin without showing a new offer prompt.
    expect(offerDialogCount, equals(1));
    expect(File(p.join(dirB.path, 'video.bin')).existsSync(), isTrue);
    expect(File(p.join(dirB.path, 'video (1).bin')).existsSync(), isFalse);
    expect(await File(p.join(dirB.path, 'video.bin')).readAsBytes(),
        equals(payload));

    await sub.cancel();
    await engineA.dispose();
    await engineB.dispose();
    await tempDir.delete(recursive: true);
  });

  test('Explicit cancelTransfer deletes .tmp/.swarmdrop while unexpected interruption keeps them and resumes',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('swarmdrop_cancel_delete_');
    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();

    final payload = Uint8List(16 * 1024 * 1024);
    for (int i = 0; i < payload.length; i++) {
      payload[i] = (i * 13 + 7) % 251;
    }
    final srcFile = File(p.join(dirA.path, 'clip.bin'))
      ..writeAsBytesSync(payload);

    final idA = await TlsIdentity.generate(commonName: 'device-A');
    final idB = await TlsIdentity.generate(commonName: 'device-B');

    // ── Part 1: Explicit × cancel deletes .tmp and .swarmdrop ───────────────
    final engineA1 = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.android,
      defaultSaveDir: dirA.path,
      tlsIdentity: idA,
    );
    final engineB1 = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirB.path,
      tlsIdentity: idB,
      onIncomingOffer: (m, f) async => p.join(dirB.path, m.fileName),
    );

    await engineA1.start();
    final portB1 = await engineB1.start();
    final peerB1 = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portB1,
      certFingerprint: idB.fingerprint,
    );

    final bGotChunk1 = Completer<void>();
    final bCancelled = Completer<void>();
    late final TransferSession firstSession;
    bool cancelTriggered = false;
    engineB1.sessionUpdates.listen((s) {
      if (s.bytesTransferred > 0 && !bGotChunk1.isCompleted) {
        bGotChunk1.complete();
        if (!cancelTriggered) {
          cancelTriggered = true;
          engineA1.cancelTransfer(s.manifest.transferId);
        }
      }
      if (s.status == TransferStatus.cancelled && !bCancelled.isCompleted) {
        bCancelled.complete();
      }
    });

    firstSession = await engineA1.sendFile(srcFile, [peerB1]);
    expect(firstSession.manifest.transferId, isNotEmpty);
    await bGotChunk1.future.timeout(const Duration(seconds: 10));
    await bCancelled.future.timeout(const Duration(seconds: 10));
    await ChunkStore.waitForPendingOps(dirB);

    final tmpFile = File(p.join(dirB.path, 'clip.bin.tmp'));
    final sidecarFile = File(p.join(dirB.path, 'clip.bin.tmp.swarmdrop'));
    expect(tmpFile.existsSync(), isFalse);
    expect(sidecarFile.existsSync(), isFalse);

    await engineA1.dispose();
    await engineB1.dispose();

    // ── Part 2: Non-cancel interruption keeps .tmp/.swarmdrop & resumes ─────
    final engineA2 = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.android,
      defaultSaveDir: dirA.path,
      tlsIdentity: idA,
    );
    final engineB2 = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirB.path,
      tlsIdentity: idB,
      onIncomingOffer: (m, f) async => p.join(dirB.path, m.fileName),
    );

    await engineA2.start();
    final portB2 = await engineB2.start();
    final peerB2 = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portB2,
      certFingerprint: idB.fingerprint,
    );

    final bGotChunk2 = Completer<void>();
    final bInterrupted = Completer<void>();
    String? secondId;
    bool dropTriggered = false;
    engineB2.sessionUpdates.listen((s) {
      secondId ??= s.manifest.transferId;
      if (s.bytesTransferred > 0 && !bGotChunk2.isCompleted) {
        bGotChunk2.complete();
        if (!dropTriggered) {
          dropTriggered = true;
          unawaited(engineA2.dispose());
        }
      }
      if (s.status == TransferStatus.paused && !bInterrupted.isCompleted) {
        bInterrupted.complete();
      }
    });

    await engineA2.sendFile(srcFile, [peerB2]);
    await bGotChunk2.future.timeout(const Duration(seconds: 10));
    await bInterrupted.future.timeout(const Duration(seconds: 10));
    await ChunkStore.waitForPendingOps(dirB);

    expect(tmpFile.existsSync(), isTrue);
    expect(sidecarFile.existsSync(), isTrue);

    // New sender re-picks the same file: receiver resumes from saved chunks
    final engineA3 = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.android,
      defaultSaveDir: dirA.path,
      tlsIdentity: idA,
    );
    await engineA3.start();

    int? initialResumedBytes;
    final bCompleted = Completer<void>();
    String? thirdId;
    final sub = engineB2.sessionUpdates.listen((s) {
      final isThird = thirdId != null
          ? s.manifest.transferId == thirdId
          : (s.manifest.transferId != secondId &&
              s.status != TransferStatus.cancelled);
      if (isThird) {
        initialResumedBytes ??= s.bytesTransferred;
        if (s.status == TransferStatus.completed && !bCompleted.isCompleted) {
          bCompleted.complete();
        }
      }
    });

    final thirdSession = await engineA3.sendFile(srcFile, [peerB2]);
    thirdId = thirdSession.manifest.transferId;
    await bCompleted.future.timeout(const Duration(seconds: 20));

    expect(initialResumedBytes, isNotNull);
    expect(initialResumedBytes!, greaterThan(0));
    expect(File(p.join(dirB.path, 'clip.bin')).readAsBytesSync(), equals(payload));

    await sub.cancel();
    await engineA3.dispose();
    await engineB2.dispose();
    await tempDir.delete(recursive: true);
  });

  test('Fast LAN Mode transfers via plain TCP while TLS toggle enforces encrypted sockets',
      () async {
    final parsed = PeerInfo.fromJson({
      'deviceId': 'peer-x',
      'deviceName': 'Peer X',
      'platform': 'windows',
      'ip': '127.0.0.1',
      'tcpPort': 51821,
      'fastPort': 51822,
    });
    expect(parsed.fastPort, equals(51822));
    expect(parsed.toJson()['fastPort'], equals(51822));

    final tempDir =
        await Directory.systemTemp.createTemp('swarmdrop_fast_tls_toggle_');
    final dirA = Directory(p.join(tempDir.path, 'A'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'B'))..createSync();
    final payload = Uint8List(2 * 1024 * 1024 + 555);
    for (int i = 0; i < payload.length; i++) {
      payload[i] = (i * 19 + 1) % 251;
    }
    final srcFile = File(p.join(dirA.path, 'fast.bin'))..writeAsBytesSync(payload);

    final idA = await TlsIdentity.generate(commonName: 'A');
    final idB = await TlsIdentity.generate(commonName: 'B');

    final engineA = TransferEngine(
      deviceId: 'dev-a',
      deviceName: 'Dev A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
      encryptFileTransfers: false,
      tlsIdentity: idA,
    );
    final engineB = TransferEngine(
      deviceId: 'dev-b',
      deviceName: 'Dev B',
      platform: DevicePlatform.android,
      defaultSaveDir: dirB.path,
      encryptFileTransfers: false,
      tlsIdentity: idB,
      onIncomingOffer: (m, f) async => p.join(dirB.path, m.fileName),
    );

    await engineA.start();
    final portB = await engineB.start();
    expect(engineA.advertisedFastPort, greaterThan(0));
    expect(engineB.advertisedFastPort, greaterThan(0));

    // Pairing MUST still use encrypted TLS even in Fast LAN mode.
    final pairConn = await engineA.connectToPeer(
      PeerInfo(
        deviceId: 'dev-b',
        deviceName: 'Dev B',
        platform: DevicePlatform.android,
        ip: '127.0.0.1',
        tcpPort: portB,
        fastPort: engineB.advertisedFastPort,
        certFingerprint: idB.fingerprint,
      ),
      isPairing: true,
    );
    expect(pairConn.isEncrypted, isTrue);
    await pairConn.close();

    // Data transfer uses fastPort (plain TCP) when both allow Fast LAN mode.
    final doneFast = Completer<void>();
    final sub1 = engineB.sessionUpdates.listen((s) {
      if (s.status == TransferStatus.completed && !doneFast.isCompleted) {
        doneFast.complete();
      }
    });
    await engineA.sendFile(
      srcFile,
      [
        PeerInfo(
          deviceId: 'dev-b',
          deviceName: 'Dev B',
          platform: DevicePlatform.android,
          ip: '127.0.0.1',
          tcpPort: portB,
          fastPort: engineB.advertisedFastPort,
          certFingerprint: idB.fingerprint,
        ),
      ],
    );
    await doneFast.future.timeout(const Duration(seconds: 10));
    expect(File(p.join(dirB.path, 'fast.bin')).readAsBytesSync(), equals(payload));
    await sub1.cancel();

    // Toggling TLS ON stops fastServer and enforces SecureSocket transfers.
    await engineB.setEncryptFileTransfers(true);
    expect(engineB.advertisedFastPort, equals(0));
    await engineA.setEncryptFileTransfers(true);
    expect(engineA.advertisedFastPort, equals(0));

    // Toggling back OFF restores fastPort.
    await engineB.setEncryptFileTransfers(false);
    expect(engineB.advertisedFastPort, greaterThan(0));

    await engineA.dispose();
    await engineB.dispose();
    await tempDir.delete(recursive: true);
  });
}
