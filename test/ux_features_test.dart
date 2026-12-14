import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:swarmdrop/core/models/file_manifest.dart';
import 'package:swarmdrop/core/models/peer_info.dart';
import 'package:swarmdrop/core/models/text_snippet.dart';
import 'package:swarmdrop/core/models/transfer_session.dart';
import 'package:swarmdrop/core/network/discovery_service.dart';
import 'package:swarmdrop/core/transfer/transfer_engine.dart';
import 'package:swarmdrop/services/background_service.dart';
import 'package:swarmdrop/services/transfer_service.dart';
import 'package:swarmdrop/ui/screens/home_screen.dart';
import 'package:swarmdrop/ui/widgets/peer_tile.dart';

void main() {
  test('sanitizeRelativePath preserves safe subfolders and blocks traversal', () {
    expect(
      TransferService.sanitizeRelativePath(
        'Vacation/Day1/photo.jpg',
        fallbackFileName: 'fallback.jpg',
      ),
      equals(p.joinAll(['Vacation', 'Day1', 'photo.jpg'])),
    );
    expect(
      TransferService.sanitizeRelativePath(
        r'C:\Users\..\..\etc\passwd',
        fallbackFileName: 'fallback.txt',
      ),
      equals(p.joinAll(['Users', 'etc', 'passwd'])),
    );
    expect(
      TransferService.sanitizeRelativePath(
        '../../..',
        fallbackFileName: 'safe.bin',
      ),
      equals('safe.bin'),
    );
  });

  test('FileManifest preserves batch metadata and relativePath across JSON roundtrip', () {
    final original = FileManifest(
      transferId: 't-1',
      fileName: 'img.png',
      fileSize: 1024,
      chunkSize: 512 * 1024,
      fileSha256: 'abc',
      chunks: FileManifest.generateChunks(fileSize: 1024, chunkSize: 512 * 1024),
      senderId: 'dev-a',
      relativePath: 'Photos/Trip/img.png',
      batchId: 'batch-42',
      batchCount: 5,
      batchTotalBytes: 8192,
    );

    final decoded = FileManifest.fromJson(original.toJson());
    expect(decoded.relativePath, equals('Photos/Trip/img.png'));
    expect(decoded.batchId, equals('batch-42'));
    expect(decoded.batchCount, equals(5));
    expect(decoded.batchTotalBytes, equals(8192));
  });

  test('collectSendEntries expands directories recursively with POSIX paths and deduplicates', () async {
    final tempDir = await Directory.systemTemp.createTemp('swarmdrop_collect_');
    final folder = Directory(p.join(tempDir.path, 'MyAlbum'))..createSync();
    final nested = Directory(p.join(folder.path, 'Day2'))..createSync();
    final f1 = File(p.join(folder.path, 'cover.jpg'))..writeAsBytesSync([1, 2, 3]);
    final f2 = File(p.join(nested.path, 'shot.jpg'))..writeAsBytesSync([4, 5]);

    final entries = await TransferService.collectSendEntries([folder.path, f1.path, f2.path]);
    final rels = entries.map((e) => e.relativePath).toSet();

    expect(entries.length, equals(2));
    expect(rels, contains('MyAlbum/cover.jpg'));
    expect(rels, contains('MyAlbum/Day2/shot.jpg'));

    await tempDir.delete(recursive: true);
  });

  test('TransferSession computes smoothed speed and ETA and resets on pause', () {
    final manifest = FileManifest(
      transferId: 't-speed',
      fileName: 'movie.mp4',
      fileSize: 10 * 1024 * 1024,
      chunkSize: 1024 * 1024,
      fileSha256: '',
      chunks: FileManifest.generateChunks(
        fileSize: 10 * 1024 * 1024,
        chunkSize: 1024 * 1024,
      ),
      senderId: 'sender',
    );
    final session = TransferSession(
      manifest: manifest,
      direction: TransferDirection.receiving,
      savePath: '/tmp/movie.mp4',
      status: TransferStatus.transferring,
    );

    final t0 = DateTime(2026, 1, 1, 0, 0, 0);
    session.updateSpeedSample(t0);
    session.bytesTransferred = 2 * 1024 * 1024;
    session.updateSpeedSample(t0.add(const Duration(milliseconds: 500)));

    expect(session.bytesPerSecond, closeTo(4 * 1024 * 1024, 1.0));
    expect(session.eta?.inSeconds, equals(2));

    session.resetMetrics();
    expect(session.bytesPerSecond, equals(0));
    expect(session.turnState, equals(TurnSharingState.none));
  });

  test('TransferEngine delivers text snippets, detects URLs, and transfers folder batch', () async {
    final tempDir = await Directory.systemTemp.createTemp('swarmdrop_ux_e2e_');
    final dirA = Directory(p.join(tempDir.path, 'A'))..createSync();
    final dirB = Directory(p.join(tempDir.path, 'B'))..createSync();

    final srcSub = Directory(p.join(dirA.path, 'Docs', 'Sub'))..createSync(recursive: true);
    final f1 = File(p.join(dirA.path, 'Docs', 'readme.txt'))
      ..writeAsBytesSync(Uint8List.fromList(List.generate(64 * 1024, (i) => i % 256)));
    final f2 = File(p.join(srcSub.path, 'notes.bin'))
      ..writeAsBytesSync(Uint8List.fromList(List.generate(32 * 1024, (i) => (i * 3) % 256)));

    final receivedSnippets = <TextSnippetItem>[];
    final snippetCompleter = Completer<void>();

    final engineA = TransferEngine(
      deviceId: 'dev-a',
      deviceName: 'Alice PC',
      platform: DevicePlatform.windows,
      defaultSaveDir: dirA.path,
    );
    final engineB = TransferEngine(
      deviceId: 'dev-b',
      deviceName: 'Bob Phone',
      platform: DevicePlatform.android,
      defaultSaveDir: dirB.path,
      onTextSnippetReceived: (s) {
        receivedSnippets.add(s);
        if (receivedSnippets.length >= 2 && !snippetCompleter.isCompleted) {
          snippetCompleter.complete();
        }
      },
      onIncomingOffer: (m, f) async {
        final safeRel = TransferService.sanitizeRelativePath(
          m.relativePath.isNotEmpty ? m.relativePath : m.fileName,
          fallbackFileName: m.fileName,
        );
        final outPath = p.join(dirB.path, safeRel);
        Directory(p.dirname(outPath)).createSync(recursive: true);
        return outPath;
      },
    );

    await engineA.start();
    final portB = await engineB.start();
    final peerB = PeerInfo(
      deviceId: 'dev-b',
      deviceName: 'Bob Phone',
      platform: DevicePlatform.android,
      ip: '127.0.0.1',
      tcpPort: portB,
    );

    // 1. Send text + URL snippets
    final okText = await engineA.sendTextSnippet('Meet at 5pm', [peerB]);
    final okUrl = await engineA.sendTextSnippet('https://swarmdrop.local/test', [peerB]);
    expect(okText, isTrue);
    expect(okUrl, isTrue);

    await snippetCompleter.future.timeout(const Duration(seconds: 5));
    expect(receivedSnippets.length, equals(2));
    expect(receivedSnippets[0].text, equals('Meet at 5pm'));
    expect(receivedSnippets[0].isUrl, isFalse);
    expect(receivedSnippets[1].text, equals('https://swarmdrop.local/test'));
    expect(receivedSnippets[1].isUrl, isTrue);

    // Reject empty & oversized text snippets cleanly
    expect(await engineA.sendTextSnippet('   ', [peerB]), isFalse);
    await expectLater(
      engineA.sendTextSnippet('x' * (kMaxSnippetBytes + 1), [peerB]),
      throwsArgumentError,
    );

    // 2. Send batch folder with nested path
    final completedIds = <String>{};
    final batchDone = Completer<void>();
    final sub = engineB.sessionUpdates.listen((s) {
      if (s.status == TransferStatus.completed) {
        completedIds.add(s.manifest.transferId);
        if (completedIds.length == 2 && !batchDone.isCompleted) {
          batchDone.complete();
        }
      }
    });

    final s1 = await engineA.sendFile(
      f1,
      [peerB],
      relativePath: 'Docs/readme.txt',
      batchId: 'b-1',
      batchCount: 2,
      batchTotalBytes: await f1.length() + await f2.length(),
    );
    final s2 = await engineA.sendFile(
      f2,
      [peerB],
      relativePath: 'Docs/Sub/notes.bin',
      batchId: 'b-1',
      batchCount: 2,
      batchTotalBytes: await f1.length() + await f2.length(),
    );

    await batchDone.future.timeout(const Duration(seconds: 10));
    expect(completedIds, containsAll([s1.manifest.transferId, s2.manifest.transferId]));
    expect(
      File(p.join(dirB.path, 'Docs', 'readme.txt')).readAsBytesSync(),
      equals(f1.readAsBytesSync()),
    );
    expect(
      File(p.join(dirB.path, 'Docs', 'Sub', 'notes.bin')).readAsBytesSync(),
      equals(f2.readAsBytesSync()),
    );

    await sub.cancel();
    await engineA.dispose();
    await engineB.dispose();
    await tempDir.delete(recursive: true);
  });

  testWidgets('SendTextDialog cancels cleanly after paste without controller disposal error',
      (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': 'https://example.com/pasted'};
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    String? result = 'sentinel';
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () async {
                result = await showDialog<String>(
                  context: context,
                  builder: (_) => const SendTextDialog(targetLabel: 'Phone'),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Paste from clipboard'));
    await tester.pumpAndSettle();
    expect(find.text('https://example.com/pasted'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(result, isNull);
  });

  testWidgets('BackgroundPlatformBridge syncs state and receives stop callback',
      (tester) async {
    const channel = MethodChannel('com.example.swarmdrop/background');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    bool stopped = false;
    bool appClosed = false;
    final bridge = BackgroundPlatformBridge();
    bridge.init(
      onUserStoppedFromSystem: () => stopped = true,
      onAppClosed: () => appClosed = true,
    );

    await bridge.syncState(
      backgroundModeEnabled: true,
      hasActiveTransfers: true,
      activeCount: 2,
      summary: 'Active: 2 transfers',
    );

    if (Platform.isWindows || Platform.isAndroid) {
      expect(calls.length, equals(1));
      expect(calls.first.method, equals('syncBackgroundState'));
      expect(calls.first.arguments['backgroundEnabled'], isTrue);
      expect(calls.first.arguments['activeCount'], equals(2));
    }

    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      'com.example.swarmdrop/background',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('onBackgroundStopped'),
      ),
      (_) {},
    );
    expect(stopped, isTrue);

    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      'com.example.swarmdrop/background',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('onAppClosed'),
      ),
      (_) {},
    );
    expect(appClosed, isTrue);
  });

  test('TransferService multi-peer Group Drop target selection logic', () {
    final svc = TransferService();
    final p1 = PeerInfo(
        deviceId: 'p1',
        deviceName: 'Peer 1',
        platform: DevicePlatform.android,
        ip: '10.0.0.1',
        tcpPort: 51821);
    final p2 = PeerInfo(
        deviceId: 'p2',
        deviceName: 'Peer 2',
        platform: DevicePlatform.windows,
        ip: '10.0.0.2',
        tcpPort: 51821);
    final p3 = PeerInfo(
        deviceId: 'p3',
        deviceName: 'Peer 3',
        platform: DevicePlatform.android,
        ip: '10.0.0.3',
        tcpPort: 51821);
    svc.peers = [p1, p2, p3];
    svc.peerConnectionStatus['p1'] = PeerConnectionState.connected;
    svc.peerConnectionStatus['p2'] = PeerConnectionState.connected;
    svc.peerConnectionStatus['p3'] = PeerConnectionState.idle;

    // Default (none selected): targets all connected peers
    expect(svc.activeSendTargets.map((p) => p.deviceId), equals(['p1', 'p2']));

    // Selecting p2 narrows send targets to [p2], while idle p3 cannot be selected
    svc.toggleTargetSelection('p2');
    svc.toggleTargetSelection('p3');
    expect(svc.activeSendTargets.map((p) => p.deviceId), equals(['p2']));

    svc.selectAllConnectedTargets();
    expect(svc.activeSendTargets.map((p) => p.deviceId), equals(['p1', 'p2']));

    svc.clearSelectedTargets();
    expect(svc.selectedTargetIds, isEmpty);
    expect(svc.activeSendTargets.map((p) => p.deviceId), equals(['p1', 'p2']));
  });

  test('TransferService device name sanitization, live update, and reset', () async {
    expect(TransferService.sanitizeDeviceName('  Pixel   8 Pro  '), equals('Pixel 8 Pro'));
    expect(TransferService.sanitizeDeviceName('   '), isEmpty);
    final longName = 'A' * 60;
    expect(
      TransferService.sanitizeDeviceName(longName).length,
      equals(TransferService.maxDeviceNameLength),
    );

    final svc = TransferService();
    await svc.setDeviceName('  Aman Phone  ');
    expect(svc.deviceName, equals('Aman Phone'));
    expect(svc.hasCustomDeviceName, isTrue);

    await svc.setDeviceName('   ');
    expect(svc.hasCustomDeviceName, isFalse);
    expect(svc.deviceName, equals(svc.defaultDeviceName));

    final discovery = DiscoveryService(
      deviceId: 'd1',
      deviceName: 'Old Name',
      platform: DevicePlatform.android,
      tcpPort: 51821,
    );
    discovery.addKnownPeer(PeerInfo(
      deviceId: 'p1',
      deviceName: 'Pixel 7',
      platform: DevicePlatform.android,
      ip: '127.0.0.1',
      tcpPort: 51822,
    ));
    final updates = <List<PeerInfo>>[];
    final sub = discovery.peerStream.listen(updates.add);
    discovery.updatePeerName('p1', 'Custom Pixel');
    await pumpEventQueue();
    expect(updates.last.single.deviceName, equals('Custom Pixel'));
    await sub.cancel();
  });

  testWidgets('EditDeviceNameDialog saves, resets, and cancels cleanly',
      (tester) async {
    String? result = 'sentinel';
    String currentName = 'Pixel 8';
    const defaultName = 'Pixel 8';

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: ElevatedButton(
              onPressed: () async {
                result = await showDialog<String>(
                  context: context,
                  builder: (_) => EditDeviceNameDialog(
                    currentName: currentName,
                    defaultName: defaultName,
                  ),
                );
              },
              child: const Text('Rename'),
            ),
          ),
        ),
      ),
    );

    // 1. Save custom name
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '  Aman Pixel  ');
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(result, equals('Aman Pixel'));
    expect(tester.takeException(), isNull);

    // 2. Reset to default when custom name differs from default
    currentName = 'Aman Pixel';
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reset to default'));
    await tester.pumpAndSettle();
    expect(result, equals(''));
    expect(tester.takeException(), isNull);

    // 3. Cancel cleanly
    result = 'sentinel';
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(result, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PeerTile shows platform label and hides peer IP address',
      (tester) async {
    final peer = PeerInfo(
      deviceId: 'peer-1',
      deviceName: 'Pixel 8',
      platform: DevicePlatform.android,
      ip: '192.168.1.42',
      tcpPort: 51821,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PeerTile(
            peer: peer,
            selected: false,
            onTap: () {},
          ),
        ),
      ),
    );

    expect(find.text('Pixel 8'), findsOneWidget);
    expect(find.text('Android'), findsOneWidget);
    expect(find.text('192.168.1.42'), findsNothing);
  });
}
