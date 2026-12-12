import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:swarmdrop/core/models/peer_info.dart';
import 'package:swarmdrop/core/models/transfer_session.dart';
import 'package:swarmdrop/core/transfer/transfer_engine.dart';

void main() {
  test('Closing/cancelling transfer on one node removes it on the other node', () async {
    final tempDir = await Directory.systemTemp.createTemp('swarmdrop_cancel_test_');

    final dirA = Directory(p.join(tempDir.path, 'nodeA'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'nodeB'))..createSync();

    final fileA = File(p.join(dirA.path, 'fileA.bin'));
    final dataA = Uint8List(8 * 1024 * 1024);
    await fileA.writeAsBytes(dataA);

    late TransferEngine engineA;
    late TransferEngine engineB;

    engineA = TransferEngine(
      deviceId: 'device-A',
      deviceName: 'Device A',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
      onIncomingOffer: (manifest, from) async => p.join(dirA.path, 'received_${manifest.fileName}'),
    );

    engineB = TransferEngine(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirB.path,
      onIncomingOffer: (manifest, from) async => p.join(dirB.path, 'received_${manifest.fileName}'),
    );

    final portB = await engineB.start();

    final peerB = PeerInfo(
      deviceId: 'device-B',
      deviceName: 'Device B',
      platform: DevicePlatform.windows,
      ip: '127.0.0.1',
      tcpPort: portB,
    );

    final bStarted = Completer<void>();
    final bCancelled = Completer<void>();

    engineB.sessionUpdates.listen((session) {
      if (session.status == TransferStatus.transferring && !bStarted.isCompleted) {
        bStarted.complete();
      }
      if (session.status == TransferStatus.cancelled && !bCancelled.isCompleted) {
        bCancelled.complete();
      }
    });

    final sessionA = await engineA.sendFile(fileA, [peerB]);
    await bStarted.future.timeout(const Duration(seconds: 5));

    // Cancel on A
    engineA.cancelTransfer(sessionA.manifest.transferId);

    // Wait for B to receive cancellation
    await bCancelled.future.timeout(const Duration(seconds: 5));
    expect(bCancelled.isCompleted, isTrue);

    await engineA.dispose();
    await engineB.dispose();
    await Future.delayed(const Duration(milliseconds: 100));
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });
}
