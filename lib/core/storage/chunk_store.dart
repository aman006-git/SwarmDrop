import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/file_manifest.dart';
import '../transfer/file_chunker.dart';

/// Handles the on-disk side of resumability for one incoming file:
///  1. Writes all chunks to a temporary file (<destination>.tmp) so the
///     real destination only appears when the transfer is complete.
///     This prevents a partial/corrupt file from being left behind if the
///     transfer is cancelled or the app crashes mid-way.
///  2. Pre-allocates the temp file to its final size (sparse on most
///     filesystems) so any chunk can be written straight to its final
///     [ChunkInfo.offset] regardless of arrival order.
///  3. Persists a tiny ".swarmdrop" sidecar file containing the manifest
///     + the have-bitset after every N writes for resumability.
///  4. [finalize] flushes, closes, and renames the .tmp → final name.
///  5. [close] (cancel path) deletes the .tmp and the sidecar so nothing
///     is left behind.
class ChunkStore {
  /// The FINAL destination (e.g. video.mp4) — only exists after finalize().
  final File destination;

  /// The temp file written to during the transfer (e.g. video.mp4.tmp).
  final File _tmpFile;

  final File _stateFile;
  final FileManifest manifest;
  late final Map<String, dynamic> _cachedManifestJson = manifest.toJson();
  late RandomAccessFile _raf;
  final Uint8List haveBitset;
  Future<void> _writeQueue = Future.value();
  bool _closed = false;
  bool _finalized = false;

  ChunkStore._(this.destination, this._tmpFile, this._stateFile, this.manifest, this.haveBitset);

  static File _sidecarFor(File tmpFile) => File('${tmpFile.path}.swarmdrop');
  static File _tmpFor(File destination) => File('${destination.path}.tmp');

  /// Per-destination-path async mutex so rapid pause -> resume cycles never
  /// overlap `suspend()`/`close()` with a subsequent `open()` on the same files.
  static final Map<String, Future<void>> _pathLocks = {};

  static Future<T> _withPathLock<T>(
      String destinationPath, Future<T> Function() action) async {
    final prev = _pathLocks[destinationPath] ?? Future.value();
    final completer = Completer<void>();
    _pathLocks[destinationPath] = completer.future;
    try {
      await prev;
    } catch (_) {}
    try {
      return await action();
    } finally {
      completer.complete();
      if (identical(_pathLocks[destinationPath], completer.future)) {
        _pathLocks.remove(destinationPath);
      }
    }
  }

  /// Opens (creating or resuming) storage for [manifest] at [destinationPath].
  /// All writes go to [destinationPath].tmp until [finalize] is called.
  static Future<ChunkStore> open(
      FileManifest manifest, String destinationPath,
      {Uint8List? preserveBitset}) {
    return _withPathLock(destinationPath, () async {
      final destination = File(destinationPath);
      final tmpFile = _tmpFor(destination);
      final sidecar = _sidecarFor(tmpFile);
      Uint8List bitset = Uint8List(manifest.chunkCount);

      if (preserveBitset != null &&
          preserveBitset.length == manifest.chunkCount &&
          await tmpFile.exists()) {
        bitset = Uint8List.fromList(preserveBitset);
      } else if (await tmpFile.exists() && await sidecar.exists()) {
        // Resume path: trust the sidecar's bitset if it matches this manifest.
        try {
          final saved =
              jsonDecode(await sidecar.readAsString()) as Map<String, dynamic>;
          final savedHave = saved['have'];
          if (saved['transferId'] == manifest.transferId &&
              savedHave is List &&
              savedHave.length == manifest.chunkCount) {
            bitset = Uint8List.fromList(List<int>.from(savedHave));
          }
        } catch (_) {
          // Corrupt sidecar — start fresh.
          bitset = Uint8List(manifest.chunkCount);
        }
      } else {
        // Fresh start — create the temp file.
        await tmpFile.create(recursive: true);
      }

      // Use FileMode.append so existing data is NOT truncated on resume.
      final raf = await tmpFile.open(mode: FileMode.append);
      // Pre-allocate full size so random-offset writes are always valid.
      if (await tmpFile.length() != manifest.fileSize) {
        await raf.truncate(manifest.fileSize);
      }

      final store = ChunkStore._(destination, tmpFile, sidecar, manifest, bitset);
      store._raf = raf;
      await store._persistState();
      return store;
    });
  }

  /// The file currently being written to (the .tmp during transfer).
  /// Use this when reading chunks for relay purposes.
  File get activeFile => _tmpFile;

  List<int> get missingIndices => [
        for (int i = 0; i < haveBitset.length; i++)
          if (haveBitset[i] == 0) i
      ];

  List<int> get haveIndices => [
        for (int i = 0; i < haveBitset.length; i++)
          if (haveBitset[i] == 1) i
      ];

  bool get isComplete => !haveBitset.contains(0);

  /// Writes+verifies one chunk at its correct file offset, then persists
  /// the updated bitset. Returns false (and does NOT mark it received) if
  /// the bytes fail hash verification, so the caller can re-request it —
  /// from the same peer or a different swarm peer.
  int _writesSincePersist = 0;

  Future<bool> writeChunk(int index, List<int> bytes,
      {bool skipVerify = false}) async {
    if (_closed || _finalized) return false;
    if (index < 0 || index >= manifest.chunks.length) return false;
    final chunk = manifest.chunks[index];
    if (!skipVerify && !await FileChunker.verifyChunk(bytes, chunk)) {
      return false;
    }

    final prevQueue = _writeQueue;
    final completer = Completer<void>();
    _writeQueue = completer.future;

    try {
      await prevQueue;
    } catch (_) {}

    try {
      if (_closed || _finalized) return false;
      await _raf.setPosition(chunk.offset);
      await _raf.writeFrom(bytes);
      haveBitset[index] = 1;
      _writesSincePersist++;
      if (isComplete || _writesSincePersist >= 48) {
        _writesSincePersist = 0;
        await _persistState();
      }
      return true;
    } catch (e) {
      return false;
    } finally {
      completer.complete();
    }
  }

  Future<void> _persistState() async {
    try {
      await _stateFile.writeAsString(jsonEncode({
        'transferId': manifest.transferId,
        'fileName': manifest.fileName,
        'have': haveBitset.toList(),
        'manifest': _cachedManifestJson,
      }));
    } catch (_) {}
  }

  /// Call once [isComplete]: flushes, closes the RAF, renames the .tmp
  /// file to the final destination, and deletes the sidecar.
  Future<void> finalize() async {
    final prevQueue = _writeQueue;
    final completer = Completer<void>();
    _writeQueue = completer.future;

    try {
      await prevQueue;
    } catch (_) {}

    if (_finalized || _closed) {
      completer.complete();
      return;
    }
    _finalized = true;
    _closed = true;

    try {
      await _raf.flush();
      await _raf.close();
    } catch (_) {}

    // Rename .tmp → final destination (with retries for Windows file lock release).
    int retries = 0;
    while (retries < 10) {
      try {
        if (await destination.exists()) {
          try {
            await destination.delete();
          } catch (_) {}
        }
        await _tmpFile.rename(destination.path);
        break;
      } catch (_) {
        retries++;
        if (retries >= 10) {
          // Fallback: copy and delete
          try {
            if (await _tmpFile.exists()) {
              await _tmpFile.copy(destination.path);
              await _tmpFile.delete();
            }
          } catch (_) {}
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }
    }
    // Sidecar is no longer needed.
    if (await _stateFile.exists()) {
      try {
        await _stateFile.delete();
      } catch (_) {}
    }
    completer.complete();
  }

  /// Call when the connection is lost unexpectedly (not a user cancel):
  /// persists the current bitset and closes the RAF, but leaves both the
  /// .tmp file and .swarmdrop sidecar on disk so the transfer can be
  /// resumed if the sender reconnects with the same transferId.
  Future<void> suspend() {
    return _withPathLock(destination.path, () async {
      final prevQueue = _writeQueue;
      final completer = Completer<void>();
      _writeQueue = completer.future;

      try {
        await prevQueue;
      } catch (_) {}

      if (_closed || _finalized) {
        completer.complete();
        return;
      }
      _closed = true;

      try {
        await _persistState();
        await _raf.close();
      } catch (_) {}
      finally {
        completer.complete();
      }
    });
  }

  /// Call on cancellation: deletes the .tmp file and the sidecar so no
  /// partial/debris files are left on disk.
  Future<void> close() {
    return _withPathLock(destination.path, () async {
      final prevQueue = _writeQueue;
      final completer = Completer<void>();
      _writeQueue = completer.future;

      try {
        await prevQueue;
      } catch (_) {}

      if (_closed || _finalized) {
        completer.complete();
        return;
      }
      _closed = true;

      try {
        await _raf.close();
      } catch (_) {}

      if (await _tmpFile.exists()) {
        try { await _tmpFile.delete(); } catch (_) {}
      }
      if (await _stateFile.exists()) {
        try { await _stateFile.delete(); } catch (_) {}
      }
      completer.complete();
    });
  }

  /// Deletes the .tmp and .swarmdrop files for a suspended session whose
  /// [ChunkStore] instance is no longer in memory (paused → explicit cancel).
  /// [destinationPath] is the intended final path (e.g. /…/video.mp4).
  static Future<void> deleteOrphanedFiles(String destinationPath) {
    return _withPathLock(destinationPath, () async {
      final destination = File(destinationPath);
      final tmpFile = _tmpFor(destination);
      final sidecar = _sidecarFor(tmpFile);
      if (await tmpFile.exists()) {
        try { await tmpFile.delete(); } catch (_) {}
      }
      if (await sidecar.exists()) {
        try { await sidecar.delete(); } catch (_) {}
      }
    });
  }

  static Future<void> waitForPendingOps([Directory? rootDir]) async {
    final prefix = rootDir?.path;
    while (true) {
      final active = <Future<void>>[];
      for (final entry in _pathLocks.entries) {
        if (prefix == null || entry.key.startsWith(prefix)) {
          active.add(entry.value);
        }
      }
      if (active.isEmpty) break;
      await Future.wait(active.map((f) => f.catchError((_) {})));
    }
  }

  /// Scans [rootDir] recursively for unfinished `<dest>.tmp` + `.swarmdrop`
  /// sidecar pairs saved before a pause or app exit so they can be restored
  /// into the transfer list and resumed after restart.
  static Future<
          List<({FileManifest manifest, String savePath, Uint8List haveBitset})>>
      scanIncompleteInDir(Directory rootDir) async {
    await waitForPendingOps(rootDir);
    if (!await rootDir.exists()) return const [];
    final found =
        <({FileManifest manifest, String savePath, Uint8List haveBitset})>[];
    final seenIds = <String>{};

    await for (final entity
        in rootDir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      if (!entity.path.endsWith('.tmp.swarmdrop')) continue;

      final tmpPath =
          entity.path.substring(0, entity.path.length - '.swarmdrop'.length);
      final destPath = tmpPath.substring(0, tmpPath.length - '.tmp'.length);
      if (!await File(tmpPath).exists()) continue;

      try {
        final raw = jsonDecode(await entity.readAsString());
        if (raw is! Map<String, dynamic>) continue;
        final rawManifest = raw['manifest'];
        final rawHave = raw['have'];
        if (rawManifest is! Map || rawHave is! List) continue;
        final manifest =
            FileManifest.fromJson(Map<String, dynamic>.from(rawManifest));
        if (manifest.transferId.isEmpty ||
            rawHave.length != manifest.chunkCount) {
          continue;
        }
        final bitset = Uint8List.fromList(List<int>.from(rawHave));
        if (!bitset.contains(0)) {
          // Already 100% received before crash/exit — finalize cleanly.
          final store = await ChunkStore.open(manifest, destPath);
          if (store.isComplete) {
            await store.finalize();
          } else {
            await store.suspend();
          }
          continue;
        }
        if (seenIds.add(manifest.transferId)) {
          found.add((
            manifest: manifest,
            savePath: destPath,
            haveBitset: bitset,
          ));
        }
      } catch (_) {
        // Skip malformed or legacy partial sidecars.
      }
    }
    return found;
  }

  /// Checks whether a previously saved [prev] manifest represents the exact
  /// same file from [senderId] as [incoming] so partial `.tmp` chunks can be
  /// safely reused even if the sender assigned a new transferId.
  static bool manifestsMatchForResume(
    FileManifest prev,
    FileManifest incoming,
    String senderId,
  ) {
    if (prev.senderId != senderId && prev.senderId != incoming.senderId) {
      return false;
    }
    if (prev.fileName != incoming.fileName ||
        prev.fileSize != incoming.fileSize ||
        prev.chunkSize != incoming.chunkSize ||
        prev.chunkCount != incoming.chunkCount) {
      return false;
    }
    if (prev.fileSha256.isNotEmpty &&
        incoming.fileSha256.isNotEmpty &&
        prev.fileSha256 != incoming.fileSha256) {
      return false;
    }
    if (prev.chunks.isNotEmpty && incoming.chunks.isNotEmpty) {
      final hPrev0 = prev.chunks.first.sha256;
      final hIn0 = incoming.chunks.first.sha256;
      if (hPrev0.isNotEmpty && hIn0.isNotEmpty && hPrev0 != hIn0) {
        return false;
      }
      final hPrevLast = prev.chunks.last.sha256;
      final hInLast = incoming.chunks.last.sha256;
      if (hPrevLast.isNotEmpty &&
          hInLast.isNotEmpty &&
          hPrevLast != hInLast) {
        return false;
      }
    }
    return true;
  }

  /// Finds the first unfinished on-disk `.tmp` + `.swarmdrop` pair inside
  /// [rootDir] that matches [incoming] from [senderId].
  static Future<
          ({FileManifest manifest, String savePath, Uint8List haveBitset})?>
      findMatchingIncomplete(
    Directory rootDir,
    FileManifest incoming,
    String senderId,
  ) async {
    final all = await scanIncompleteInDir(rootDir);
    for (final entry in all) {
      if (manifestsMatchForResume(entry.manifest, incoming, senderId)) {
        return entry;
      }
    }
    return null;
  }
}
