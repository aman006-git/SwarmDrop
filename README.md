# SwarmDrop

Flutter (Windows + Android) LAN file-transfer app: P2P chunk swarming,
byte-exact resumability, zero-server peer discovery. This is a **working
scaffold** — every network/transfer layer is real code, the UI is a
functional placeholder to exercise it, meant to be swapped for the Figma
design later without touching `core/` or `services/`.

## How it works, end to end

1. **Discovery** (`core/network/discovery_service.dart`) — every device
   broadcasts a small UDP packet on port `51820` every 2s announcing its
   id/name/platform/TCP port. No pairing code, no router config.

2. **Chunking** (`core/transfer/file_chunker.dart`) — the sender slices the
   file into 512 KB pieces and SHA-256-hashes each one plus the whole file.
   That per-chunk hash is the foundation everything else relies on.

3. **Wire protocol** (`core/network/protocol.dart`) — one TCP connection
   per peer pair, length-prefixed frames carrying either JSON control
   messages or raw chunk bytes. See the file header for the exact framing.

4. **Swarming** (`core/transfer/swarm_coordinator.dart`) — the "standout
   feature." When device A sends to devices B and C simultaneously, B and C
   don't just pull from A independently (which caps total throughput at
   A's single upload link). Every node gossips a `HAVE` message the instant
   it finishes a chunk, and the coordinator does peer-exchange so B and C
   connect *directly to each other* and trade chunks too. A receiver even
   serves chunks it already has to other receivers — that's the "receiving
   devices act as nodes" part.

5. **Resumability** (`core/storage/chunk_store.dart`) — the destination
   file is pre-allocated to full size on first write, so chunks land at
   their correct byte offset regardless of arrival order. A `.swarmdrop`
   sidecar file persists the have/missing bitset after every chunk. Kill
   the app at 99% and relaunch: `ChunkStore.open` reloads the bitset and
   the pull loop (`TransferEngine._pump`) only requests what's still
   missing — nothing is re-verified or re-sent.

## Project layout

```
lib/
  core/
    models/          FileManifest, ChunkInfo, PeerInfo, TransferSession
    network/          UDP discovery, TCP framing protocol, connection wrapper
    transfer/         Chunker, swarm coordinator, the main TransferEngine
    storage/          ChunkStore (resumable disk writes)
  services/
    transfer_service.dart   ChangeNotifier facade the UI consumes
  ui/
    theme/            Dark, high-contrast test theme
    screens/          HomeScreen (peer list + send + live progress)
    widgets/          PeerTile, TransferProgressCard
  main.dart
```

## Running it

```bash
flutter pub get
flutter run -d windows     # or -d <android-device-id>
```

Run it on two devices on the **same Wi-Fi network** (or Windows machines on
the same subnet) — they should find each other within ~2 seconds and appear
in "Nearby devices". Select a peer, tap "Send file", pick anything, and
watch the progress card. Try killing the app on the receiver mid-transfer
and relaunching to see resumability kick in.

## Known gaps to close before this is production-ready

- **No transport encryption yet.** Add TLS (`SecureSocket`) or at minimum
  a shared-secret handshake before shipping — right now anyone on the LAN
  can connect and request chunks.
- **Auto-accept everything.** `TransferService.onIncomingOffer` currently
  accepts every offer automatically for test purposes; wire it to a real
  accept/reject dialog.
- **No chunk-request timeout/retry.** If a swarm peer goes silent mid
  in-flight request, that chunk currently just stalls until another `HAVE`
  arrives. Add a timeout that re-issues the request to a different source.
- **Windows Firewall / Android background restrictions.** First run on
  Windows will prompt for a firewall exception for the TCP listen port —
  expected. On Android, consider a foreground service so transfers survive
  the app being backgrounded.
- **UI is intentionally minimal** — no drag-and-drop, no transfer history
  persistence, no per-chunk debug view. All of that plugs into
  `TransferService`/`TransferEngine` without core changes.
