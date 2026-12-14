<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/banner-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/images/banner-light.png">
    <img alt="SwarmDrop — Share files over Wi-Fi, peer to peer" src="docs/images/banner-dark.png" width="100%">
  </picture>
</p>

<p align="center">
  Cross-platform (<strong>Windows + Android</strong>) LAN file-transfer app featuring Fast LAN Mode (with optional TLS encryption), P2P chunk swarming, Group Drop broadcasting, a Live Swarm Visualizer, and byte-exact resumability.
</p>

---

## Download & Install

Grab the latest builds from [GitHub Releases](https://github.com/aman006-git/SwarmDrop/releases):

- **Windows Installer (recommended):** `SwarmDrop-Setup.exe` — installs SwarmDrop with Start Menu / Desktop shortcuts and standard Add/Remove Programs support.
- **Windows Portable:** `SwarmDrop-Windows.zip` — extract and run `swarmdrop.exe` directly with no installation required.
- **Android (`arm64-v8a`):** `app-release.apk` — sideload the signed APK on Android phones/tablets.

Once installed, SwarmDrop automatically checks GitHub Releases for newer versions and lets you download and install updates right from the app.

## Features

- **Zero-Config LAN Discovery** (`lib/core/network/discovery_service.dart`): Peers find each other automatically over UDP broadcast on port `51820`—no accounts, cables, or manual IP setup.
- **Fast LAN Mode & Optional TLS Encryption** (`lib/core/network/tls_identity.dart`, `lib/core/network/peer_connection.dart`): Device pairing and identity verification always run over TLS with ECDSA P-256 certificate pinning (`tcpPort`). File transfers default to **Fast LAN Mode** over direct TCP (`fastPort`) for maximum Wi-Fi speed, with an **Encrypt File Transfers (TLS)** toggle in Settings when using untrusted or public Wi-Fi.
- **Smooth Bidirectional Transfers** (`lib/core/transfer/transfer_engine.dart`): Coordinates two-way sends via Time-Division Duplex (TDD) turn sharing so simultaneous Windows ↔ Android transfers keep moving without starving either direction, with immediate turn handoff on pause/cancel.
- **One-to-Many Group Drop & P2P Swarming** (`lib/core/transfer/swarm_coordinator.dart`): When sending to 2+ paired devices, receivers exchange `PEER_LIST` + `HAVE` gossip and pull/relay verified chunks directly between each other, offloading the sender's Wi-Fi uplink.
- **Live Swarm Visualizer** (`lib/ui/widgets/swarm_visualizer_sheet.dart`): Tap any transfer card to inspect the real-time peer mesh topology, color-coded `haveBitset` chunk map, and P2P offload statistics.
- **Cross-Restart Resumable Transfers** (`lib/core/storage/chunk_store.dart`): Pre-allocates `.tmp` targets and persists `.swarmdrop` bitsets + outgoing `pending_sends.json` so unexpected interruptions resume cleanly even after restarting either device, while explicit cancel (`×`) cleans up temporary files on both peers.
- **Drag & Drop, Folders & Text Snippets**: Windows drag-and-drop onto the window or directly onto a peer tile, recursive folder sends preserving subfolders, and instant text/URL clipboard snippet sharing.
- **Background & Tray Support** (`lib/services/background_service.dart`, `SwarmDropForegroundService.kt`): Keeps active transfers alive with an Android foreground `dataSync` service and a Windows system tray status icon while running.
- **In-App Updates & CI Releases** (`lib/services/update_service.dart`, `.github/workflows/release.yml`): Checks GitHub Releases (`V1.0+`) for newer Windows (`SwarmDrop-Setup.exe` / `SwarmDrop-Windows.zip`) and Android (`app-release.apk`) builds.

## How It Works

1. **Discovery**: Devices announce their ID, name, platform, TLS `tcpPort`, optional `fastPort`, and TLS fingerprint on UDP `51820` and pair over TLS.
2. **Adaptive Chunking** (`lib/core/transfer/file_chunker.dart`): Files are split into adaptive chunks (`512 KB`, `1 MB`, or `2 MB`), with upfront per-chunk SHA-256 verification for files under `50 MB` and fast head/tail fingerprinting for larger files.
3. **Wire Protocol** (`lib/core/network/protocol.dart`): Multiplexes JSON control messages and binary chunk payloads over a length-prefixed stream (direct TCP in Fast LAN Mode, or TLS when **Encrypt File Transfers (TLS)** is enabled on either peer), with Time-Division Duplex (TDD) turn coordination for smooth bidirectional transfers.
4. **Swarming & Resume**: Each verified chunk is written straight to its byte offset inside `<file>.tmp` alongside a `.swarmdrop` bitset sidecar and announced via `HAVE` gossip so other receivers can pull chunks from peers immediately.

## Project Layout

```text
lib/
  core/
    models/          FileManifest, ChunkInfo, PeerInfo, TextSnippetItem, TransferSession
    network/         UDP discovery, TLS identity, length-prefixed frame protocol, PeerConnection
    storage/         ChunkStore (pre-allocated .tmp writes + .swarmdrop resume sidecars)
    transfer/        FileChunker, SwarmCoordinator, TransferEngine
  services/
    background_service.dart   Windows tray & Android foreground service bridge
    transfer_service.dart     App state, pairing, auto-resume, Group Drop targets
    update_service.dart       GitHub Releases update checker & installer
  ui/
    screens/         HomeScreen (peer discovery, drag-and-drop, settings, transfers)
    theme/           AppTheme (dark obsidian/slate palette)
    widgets/         PeerTile, TransferProgressCard, SwarmVisualizerSheet, CobaltWavesBackground
  main.dart
```

## Running Locally

```bash
flutter pub get
dart analyze lib test
flutter test -j 1
flutter run -d windows     # or -d <android-device-id>
```

Launch SwarmDrop on two or more devices on the **same Wi-Fi / LAN subnet** (allow Private network access if Windows Firewall prompts on first run), pair devices with one tap, and drop files, folders, or text snippets.

## Building Releases

Automated release builds run via [release.yml](.github/workflows/release.yml) whenever a version tag (`V*` / `v*`) is pushed, publishing `SwarmDrop-Setup.exe` (via [swarmdrop.iss](windows/installer/swarmdrop.iss)), `SwarmDrop-Windows.zip`, and `app-release.apk`.

To build locally:

```bash
flutter build windows --release
iscc windows/installer/swarmdrop.iss
flutter build apk --release --target-platform android-arm64
```

## License

Released under the [MIT License](LICENSE).
