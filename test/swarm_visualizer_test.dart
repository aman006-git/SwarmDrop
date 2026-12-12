import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:swarmdrop/core/models/file_manifest.dart';
import 'package:swarmdrop/core/models/peer_info.dart';
import 'package:swarmdrop/core/models/transfer_session.dart';
import 'package:swarmdrop/core/network/tls_identity.dart';
import 'package:swarmdrop/core/transfer/transfer_engine.dart';
import 'package:swarmdrop/services/transfer_service.dart';
import 'package:swarmdrop/ui/theme/app_theme.dart';
import 'package:swarmdrop/ui/widgets/swarm_visualizer_sheet.dart';
import 'package:swarmdrop/ui/widgets/transfer_progress_card.dart';

void main() {
  group('Swarm Visualizer Telemetry', () {
    test('TransferSession calculates P2P offload and relay totals accurately', () {
      const chunkSize = 512 * 1024;
      final manifest = FileManifest(
        transferId: 'tx-offload-1',
        fileName: 'archive.iso',
        fileSize: chunkSize * 4,
        chunkSize: chunkSize,
        fileSha256: '',
        senderId: 'seed-pc',
        chunks: FileManifest.generateChunks(
          fileSize: chunkSize * 4,
          chunkSize: chunkSize,
        ),
      );
      final session = TransferSession(
        manifest: manifest,
        direction: TransferDirection.receiving,
        savePath: '/tmp/archive.iso',
        status: TransferStatus.transferring,
      );

      session.markHave(0);
      session.recordChunkReceivedFrom(0, 'seed-pc', chunkSize);
      session.markHave(1);
      session.recordChunkReceivedFrom(1, 'peer-phone', chunkSize);
      session.markHave(2);
      session.recordChunkReceivedFrom(2, 'peer-tablet', chunkSize);
      session.recordChunkSentTo('peer-tablet', chunkSize);

      expect(session.bytesFromOriginalSender, equals(chunkSize));
      expect(session.bytesFromRelayPeers, equals(chunkSize * 2));
      expect(session.totalAttributedReceivedBytes, equals(chunkSize * 3));
      expect(session.p2pOffloadRatio, closeTo(2 / 3, 0.001));
      expect(session.totalBytesSentToPeers, equals(chunkSize));
      expect(session.chunkSources[1], equals('peer-phone'));
    });

    test('TransferEngine populates chunk source and peer telemetry in live transfer',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('swarmdrop_vis_engine_');
      final dirA = Directory(p.join(tempDir.path, 'A'))..createSync();
      final dirB = Directory(p.join(tempDir.path, 'B'))..createSync();

      final bytes = Uint8List(1024 * 1024 + 12345);
      for (int i = 0; i < bytes.length; i++) {
        bytes[i] = (i * 13 + 5) % 251;
      }
      final srcFile = File(p.join(dirA.path, 'sample.bin'))
        ..writeAsBytesSync(bytes);

      final idA = await TlsIdentity.generate(commonName: 'SenderPC');
      final idB = await TlsIdentity.generate(commonName: 'PhoneB');

      final bDone = Completer<TransferSession>();
      final aDone = Completer<TransferSession>();

      final engineA = TransferEngine(
        deviceId: 'dev-a',
        deviceName: 'SenderPC',
        platform: DevicePlatform.windows,
        defaultSaveDir: dirA.path,
        tlsIdentity: idA,
      );
      final engineB = TransferEngine(
        deviceId: 'dev-b',
        deviceName: 'PhoneB',
        platform: DevicePlatform.android,
        defaultSaveDir: dirB.path,
        tlsIdentity: idB,
        onIncomingOffer: (m, from) async => p.join(dirB.path, m.fileName),
      );

      await engineA.start();
      final portB = await engineB.start();

      final subA = engineA.sessionUpdates.listen((s) {
        if (s.status == TransferStatus.completed && !aDone.isCompleted) {
          aDone.complete(s);
        }
      });
      final subB = engineB.sessionUpdates.listen((s) {
        if (s.status == TransferStatus.completed && !bDone.isCompleted) {
          bDone.complete(s);
        }
      });

      final peerB = PeerInfo(
        deviceId: 'dev-b',
        deviceName: 'PhoneB',
        platform: DevicePlatform.android,
        ip: '127.0.0.1',
        tcpPort: portB,
        certFingerprint: idB.fingerprint,
      );

      await engineA.sendFile(srcFile, [peerB]);

      final recvSession =
          await bDone.future.timeout(const Duration(seconds: 15));
      final sendSession =
          await aDone.future.timeout(const Duration(seconds: 15));

      expect(recvSession.completedChunkCount,
          equals(recvSession.manifest.chunkCount));
      expect(recvSession.chunkSources.length,
          equals(recvSession.manifest.chunkCount));
      expect(recvSession.bytesFromOriginalSender, equals(bytes.length));
      expect(recvSession.peerNames['dev-a'], equals('SenderPC'));
      expect(sendSession.totalBytesSentToPeers, equals(bytes.length));

      await subA.cancel();
      await subB.cancel();
      await engineA.dispose();
      await engineB.dispose();
      await tempDir.delete(recursive: true);
    });
  });

  group('Swarm Visualizer UI', () {
    testWidgets('Tapping TransferProgressCard opens Live Swarm Visualizer and updates live',
        (tester) async {
      final svc = TransferService();
      const chunkSize = 512 * 1024;
      final manifest = FileManifest(
        transferId: 'tx-ui-1',
        fileName: 'ubuntu-24.04.iso',
        fileSize: chunkSize * 8,
        chunkSize: chunkSize,
        fileSha256: '',
        senderId: 'seed-laptop',
        chunks: FileManifest.generateChunks(
          fileSize: chunkSize * 8,
          chunkSize: chunkSize,
        ),
      );

      final session = TransferSession(
        manifest: manifest,
        direction: TransferDirection.receiving,
        savePath: '/downloads/ubuntu-24.04.iso',
        status: TransferStatus.transferring,
      );
      session.peerNames['seed-laptop'] = 'Workstation';
      session.peerNames['peer-pixel'] = 'Pixel 8';
      session.connectedSwarmPeerIds.addAll(['seed-laptop', 'peer-pixel']);
      session.peerHaveMap['peer-pixel'] = {0, 1, 2, 3, 4};
      session.markHave(0);
      session.recordChunkReceivedFrom(0, 'seed-laptop', chunkSize);
      session.markHave(1);
      session.recordChunkReceivedFrom(1, 'peer-pixel', chunkSize);
      session.inFlightChunkSources[2] = 'peer-pixel';
      session.swarmPeerCount = 2;

      svc.sessions[manifest.transferId] = session;
      svc.sessionNotifier.value = [session];

      await tester.pumpWidget(
        ChangeNotifierProvider<TransferService>.value(
          value: svc,
          child: MaterialApp(
            theme: AppTheme.dark,
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(16),
                child: TransferProgressCard(session: session),
              ),
            ),
          ),
        ),
      );

      expect(find.text('Swarm View'), findsOneWidget);
      expect(find.textContaining('50% P2P offload'), findsOneWidget);

      await tester.tap(find.byType(TransferProgressCard));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('Live Swarm Visualizer'), findsOneWidget);
      expect(find.text('PEER MESH TOPOLOGY'), findsOneWidget);
      expect(find.text('CHUNK MAP (HAVEBITSET)'), findsOneWidget);
      expect(find.text('SWARM PARTICIPANTS'), findsOneWidget);
      expect(find.text('Workstation'), findsWidgets);
      expect(find.text('Pixel 8'), findsWidgets);
      expect(find.text('2/8'), findsOneWidget);

      // Simulate live progress while the modal is open.
      session.markHave(2);
      session.recordChunkReceivedFrom(2, 'peer-pixel', chunkSize);
      session.inFlightChunkSources.remove(2);
      svc.sessionNotifier.value = [session];
      await tester.pump();

      expect(find.text('3/8'), findsOneWidget);
    });

    testWidgets('SwarmVisualizerSheet handles large chunk counts with cell aggregation',
        (tester) async {
      final svc = TransferService();
      const totalChunks = 1600;
      const chunkSize = 2 * 1024 * 1024;
      final manifest = FileManifest(
        transferId: 'tx-ui-large',
        fileName: '4k-movie.mkv',
        fileSize: totalChunks * chunkSize,
        chunkSize: chunkSize,
        fileSha256: '',
        senderId: 'seed-nas',
        chunks: FileManifest.generateChunks(
          fileSize: totalChunks * chunkSize,
          chunkSize: chunkSize,
        ),
      );

      final session = TransferSession(
        manifest: manifest,
        direction: TransferDirection.sending,
        savePath: '/movies/4k-movie.mkv',
        status: TransferStatus.completed,
      );
      for (int i = 0; i < totalChunks; i++) {
        session.haveBitset[i] = 1;
      }
      session.recalculateBytesTransferred();
      session.targetPeerIds.add('rx-phone');
      session.peerNames['seed-nas'] = 'Home PC';
      session.peerNames['rx-phone'] = 'Galaxy S24';
      session.peerHaveMap['rx-phone'] = {for (int i = 0; i < totalChunks; i++) i};
      session.recordChunkSentTo('rx-phone', manifest.fileSize);

      svc.sessions[manifest.transferId] = session;
      svc.sessionNotifier.value = [session];

      await tester.pumpWidget(
        ChangeNotifierProvider<TransferService>.value(
          value: svc,
          child: MaterialApp(
            theme: AppTheme.dark,
            home: const Scaffold(
              body: SwarmVisualizerSheet(transferId: 'tx-ui-large'),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Live Swarm Visualizer'), findsOneWidget);
      expect(find.text('1 cell = 5 chunks'), findsOneWidget);
      expect(find.text('Completed'), findsOneWidget);
      expect(find.text('1600/1600'), findsOneWidget);
    });
  });
}
