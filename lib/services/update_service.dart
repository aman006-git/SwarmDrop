import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const String kAppVersion = '1.1.2';
const String kGitHubOwner = 'aman006-git';
const String kGitHubRepo = 'SwarmDrop';

enum UpdateStatus {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  readyToInstall,
  error,
}

class AppReleaseInfo {
  final String tagName;
  final String name;
  final String notes;
  final String htmlUrl;
  final String? androidAssetUrl;
  final String? androidAssetName;
  final int? androidAssetSize;
  final String? windowsAssetUrl;
  final String? windowsAssetName;
  final int? windowsAssetSize;

  const AppReleaseInfo({
    required this.tagName,
    required this.name,
    required this.notes,
    required this.htmlUrl,
    this.androidAssetUrl,
    this.androidAssetName,
    this.androidAssetSize,
    this.windowsAssetUrl,
    this.windowsAssetName,
    this.windowsAssetSize,
  });

  factory AppReleaseInfo.fromGitHubJson(Map<String, dynamic> json) {
    final tagName = (json['tag_name'] as String? ?? '').trim();
    final rawName = (json['name'] as String? ?? '').trim();
    final notes = (json['body'] as String? ?? '').trim();
    final htmlUrl = (json['html_url'] as String? ??
            'https://github.com/$kGitHubOwner/$kGitHubRepo/releases')
        .trim();

    String? androidUrl;
    String? androidName;
    int? androidSize;
    String? windowsExeUrl;
    String? windowsExeName;
    int? windowsExeSize;
    String? windowsZipUrl;
    String? windowsZipName;
    int? windowsZipSize;

    final rawAssets = json['assets'];
    if (rawAssets is List) {
      for (final item in rawAssets) {
        if (item is! Map) continue;
        final map = Map<String, dynamic>.from(item);
        final assetName = (map['name'] as String? ?? '').trim();
        final url = (map['browser_download_url'] as String? ?? '').trim();
        final size = (map['size'] as num?)?.toInt();
        if (assetName.isEmpty || url.isEmpty) continue;

        final lower = assetName.toLowerCase();
        if (lower.endsWith('.apk') && androidUrl == null) {
          androidUrl = url;
          androidName = assetName;
          androidSize = size;
        } else if (lower.endsWith('.exe')) {
          if (windowsExeUrl == null || lower.contains('setup')) {
            windowsExeUrl = url;
            windowsExeName = assetName;
            windowsExeSize = size;
          }
        } else if (lower.endsWith('.zip')) {
          // Prefer an explicitly Windows-labeled zip if multiple zips exist.
          if (windowsZipUrl == null || lower.contains('win')) {
            windowsZipUrl = url;
            windowsZipName = assetName;
            windowsZipSize = size;
          }
        }
      }
    }

    return AppReleaseInfo(
      tagName: tagName,
      name: rawName.isNotEmpty ? rawName : tagName,
      notes: notes,
      htmlUrl: htmlUrl,
      androidAssetUrl: androidUrl,
      androidAssetName: androidName,
      androidAssetSize: androidSize,
      windowsAssetUrl: windowsExeUrl ?? windowsZipUrl,
      windowsAssetName: windowsExeName ?? windowsZipName,
      windowsAssetSize: windowsExeUrl != null ? windowsExeSize : windowsZipSize,
    );
  }

  String? assetUrlForCurrentPlatform() {
    if (Platform.isAndroid) return androidAssetUrl;
    if (Platform.isWindows) return windowsAssetUrl;
    return null;
  }

  String? assetNameForCurrentPlatform() {
    if (Platform.isAndroid) return androidAssetName;
    if (Platform.isWindows) return windowsAssetName;
    return null;
  }

  int? assetSizeForCurrentPlatform() {
    if (Platform.isAndroid) return androidAssetSize;
    if (Platform.isWindows) return windowsAssetSize;
    return null;
  }
}

/// Checks GitHub Releases for newer SwarmDrop builds and downloads/applies
/// platform updates on Android (APK installer) and Windows (ZIP self-update).
class UpdateService extends ChangeNotifier {
  final String currentVersion;
  final VoidCallback? onBeforeSelfExit;
  final Future<Map<String, dynamic>?> Function()? fetchLatestReleaseOverride;
  final Future<String> Function(
    String url,
    String fileName,
    void Function(int received, int total) onProgress,
  )? downloadAssetOverride;

  UpdateStatus status = UpdateStatus.idle;
  AppReleaseInfo? latestRelease;
  String? errorMessage;
  String? statusDetail;
  String? downloadedFilePath;
  double downloadProgress = 0.0;
  int downloadedBytes = 0;
  int totalDownloadBytes = 0;
  bool bannerDismissed = false;
  DateTime? lastCheckedAt;

  UpdateService({
    this.currentVersion = kAppVersion,
    this.onBeforeSelfExit,
    this.fetchLatestReleaseOverride,
    this.downloadAssetOverride,
  });

  bool get hasUpdate =>
      latestRelease != null &&
      isRemoteNewer(latestRelease!.tagName, currentVersion);

  bool get showHomeBanner =>
      !bannerDismissed &&
      hasUpdate &&
      (status == UpdateStatus.available ||
          status == UpdateStatus.downloading ||
          status == UpdateStatus.readyToInstall ||
          status == UpdateStatus.error);

  /// Parses tags like `V1.0`, `v1.2.3+4`, or `1.0.0-beta` into `[major, minor, patch]`.
  static List<int> parseVersionNumbers(String raw) {
    var cleaned = raw.trim();
    if (cleaned.startsWith('v') || cleaned.startsWith('V')) {
      cleaned = cleaned.substring(1);
    }
    cleaned = cleaned.split('+').first.split('-').first.trim();
    if (cleaned.isEmpty) return const [0, 0, 0];

    final parts = cleaned.split('.');
    final nums = <int>[];
    for (int i = 0; i < 3; i++) {
      if (i < parts.length) {
        final digitsOnly = RegExp(r'^\d+').stringMatch(parts[i].trim()) ?? '0';
        nums.add(int.tryParse(digitsOnly) ?? 0);
      } else {
        nums.add(0);
      }
    }
    return nums;
  }

  static bool _isPrerelease(String raw) {
    final withoutBuild = raw.trim().split('+').first;
    return withoutBuild.contains('-');
  }

  /// Returns true when [remoteTag] represents a newer version than [localVersion].
  static bool isRemoteNewer(String remoteTag, String localVersion) {
    final r = parseVersionNumbers(remoteTag);
    final l = parseVersionNumbers(localVersion);
    for (int i = 0; i < 3; i++) {
      if (r[i] > l[i]) return true;
      if (r[i] < l[i]) return false;
    }
    // Same numeric version: a stable release supersedes a local prerelease,
    // while a remote prerelease does not supersede an installed stable version.
    if (_isPrerelease(localVersion) && !_isPrerelease(remoteTag)) {
      return true;
    }
    return false;
  }

  void dismissBanner() {
    bannerDismissed = true;
    notifyListeners();
  }

  Future<void> checkForUpdates({bool silent = false}) async {
    if (status == UpdateStatus.checking || status == UpdateStatus.downloading) {
      return;
    }

    if (!silent) {
      status = UpdateStatus.checking;
      errorMessage = null;
      statusDetail = null;
      notifyListeners();
    }

    try {
      final json = await _fetchLatestReleaseJson();
      lastCheckedAt = DateTime.now();

      if (json == null) {
        if (silent) {
          status = UpdateStatus.idle;
        } else {
          status = UpdateStatus.upToDate;
          statusDetail = 'No published releases found yet';
        }
        notifyListeners();
        return;
      }

      final release = AppReleaseInfo.fromGitHubJson(json);
      latestRelease = release;

      if (isRemoteNewer(release.tagName, currentVersion)) {
        status = UpdateStatus.available;
        bannerDismissed = false;
        errorMessage = null;
        statusDetail = 'New release ${release.tagName} available';
      } else {
        if (silent) {
          status = UpdateStatus.idle;
        } else {
          status = UpdateStatus.upToDate;
          statusDetail = 'You are on the latest version (v$currentVersion)';
        }
      }
      notifyListeners();
    } catch (e) {
      if (silent) {
        status = UpdateStatus.idle;
      } else {
        status = UpdateStatus.error;
        errorMessage = 'Could not check GitHub Releases ($e)';
      }
      notifyListeners();
    }
  }

  Future<Map<String, dynamic>?> _fetchLatestReleaseJson() async {
    if (fetchLatestReleaseOverride != null) {
      return fetchLatestReleaseOverride!();
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final uri = Uri.parse(
        'https://api.github.com/repos/$kGitHubOwner/$kGitHubRepo/releases/latest',
      );
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, 'SwarmDrop/$currentVersion');
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final res = await req.close().timeout(const Duration(seconds: 12));

      if (res.statusCode == 404) {
        await res.drain<void>();
        return null;
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        await res.drain<void>();
        throw HttpException('HTTP ${res.statusCode}', uri: uri);
      }
      final body = await utf8.decodeStream(res);
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> downloadAndInstallUpdate() async {
    final release = latestRelease;
    if (release == null || status == UpdateStatus.downloading) return false;

    final assetUrl = release.assetUrlForCurrentPlatform();
    final assetName = release.assetNameForCurrentPlatform();
    if (assetUrl == null || assetName == null) {
      await openReleasePage();
      return false;
    }

    status = UpdateStatus.downloading;
    errorMessage = null;
    statusDetail = 'Downloading $assetName…';
    downloadProgress = 0.0;
    downloadedBytes = 0;
    totalDownloadBytes = release.assetSizeForCurrentPlatform() ?? 0;
    notifyListeners();

    try {
      final fileName = 'SwarmDrop-${release.tagName}-$assetName'
          .replaceAll(RegExp(r'[^\w.\-]+'), '_');
      final savedPath = await _downloadAsset(
        assetUrl,
        fileName,
        (received, total) {
          downloadedBytes = received;
          if (total > 0) {
            totalDownloadBytes = total;
            downloadProgress = (received / total).clamp(0.0, 1.0);
          }
          notifyListeners();
        },
      );

      downloadedFilePath = savedPath;
      downloadProgress = 1.0;

      if (Platform.isAndroid) {
        status = UpdateStatus.readyToInstall;
        statusDetail = 'Launching installer…';
        notifyListeners();
        final result = await OpenFilex.open(
          savedPath,
          type: 'application/vnd.android.package-archive',
        );
        if (result.type != ResultType.done) {
          status = UpdateStatus.error;
          errorMessage = result.message.isNotEmpty
              ? result.message
              : 'Tap Install and allow "Install unknown apps" for SwarmDrop';
          notifyListeners();
          return false;
        }
        return true;
      }

      if (Platform.isWindows) {
        if (savedPath.toLowerCase().endsWith('.exe')) {
          status = UpdateStatus.readyToInstall;
          statusDetail = 'Launching SwarmDrop installer…';
          notifyListeners();
          await Process.start(
            savedPath,
            ['/SP-', '/SILENT', '/SUPPRESSMSGBOXES', '/CLOSEAPPLICATIONS'],
            mode: ProcessStartMode.detached,
          );
          onBeforeSelfExit?.call();
          Future<void>.delayed(const Duration(milliseconds: 120), () {
            exit(0);
          });
          return true;
        }

        final applied = await _applyWindowsZipUpdate(savedPath);
        if (!applied) {
          status = UpdateStatus.readyToInstall;
          statusDetail = 'Downloaded update ZIP — extract and run SwarmDrop';
          notifyListeners();
          try {
            await Process.start('explorer.exe', ['/select,', savedPath]);
          } catch (_) {}
        }
        return true;
      }

      status = UpdateStatus.readyToInstall;
      statusDetail = 'Downloaded to $savedPath';
      notifyListeners();
      return true;
    } catch (e) {
      status = UpdateStatus.error;
      errorMessage = 'Update download failed: $e';
      notifyListeners();
      return false;
    }
  }

  Future<String> _downloadAsset(
    String url,
    String fileName,
    void Function(int received, int total) onProgress,
  ) async {
    if (downloadAssetOverride != null) {
      return downloadAssetOverride!(url, fileName, onProgress);
    }

    final tmpDir = await getTemporaryDirectory();
    final outFile = File(p.join(tmpDir.path, fileName));
    final partFile = File('${outFile.path}.part');
    if (await partFile.exists()) {
      await partFile.delete();
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    IOSink? sink;
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, 'SwarmDrop/$currentVersion');
      final res = await req.close();
      if (res.statusCode < 200 || res.statusCode >= 300) {
        await res.drain<void>();
        throw HttpException('Download failed with HTTP ${res.statusCode}');
      }

      final expectedTotal = res.contentLength > 0
          ? res.contentLength
          : (latestRelease?.assetSizeForCurrentPlatform() ?? 0);
      int received = 0;
      DateTime lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
      sink = partFile.openWrite();

      await for (final chunk in res) {
        sink.add(chunk);
        received += chunk.length;
        final now = DateTime.now();
        if (now.difference(lastNotify).inMilliseconds >= 120 ||
            (expectedTotal > 0 && received >= expectedTotal)) {
          lastNotify = now;
          onProgress(received, expectedTotal);
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;

      if (await outFile.exists()) {
        await outFile.delete();
      }
      await partFile.rename(outFile.path);
      return outFile.path;
    } catch (_) {
      await sink?.close();
      if (await partFile.exists()) {
        try {
          await partFile.delete();
        } catch (_) {}
      }
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  /// Checks whether the running Windows binary lives in a writable standalone
  /// release folder (not a Flutter build output or read-only Program Files).
  bool _canSelfUpdateWindowsDir(Directory installDir) {
    final normalized = installDir.path.toLowerCase();
    if (normalized.contains(r'\build\windows\')) {
      return false;
    }
    try {
      final probe = File(p.join(installDir.path, '.swarmdrop_write_probe'));
      probe.writeAsStringSync('ok');
      probe.deleteSync();
      return true;
    } catch (_) {
      return false;
    }
  }

  String _psQuote(String value) => "'${value.replaceAll("'", "''")}'";

  Future<bool> _applyWindowsZipUpdate(String zipPath) async {
    final exeFile = File(Platform.resolvedExecutable);
    final installDir = exeFile.parent;
    if (!_canSelfUpdateWindowsDir(installDir)) {
      return false;
    }

    final tmpDir = await getTemporaryDirectory();
    final stagingDir = p.join(tmpDir.path, 'swarmdrop_update_stage');
    final scriptFile = File(p.join(tmpDir.path, 'swarmdrop_apply_update.ps1'));
    final script = '''
\$ErrorActionPreference = 'Stop'
\$targetPid = $pid
\$zipPath = ${_psQuote(zipPath)}
\$stageDir = ${_psQuote(stagingDir)}
\$installDir = ${_psQuote(installDir.path)}
\$exePath = ${_psQuote(exeFile.path)}

for (\$i = 0; \$i -lt 40; \$i++) {
  if (-not (Get-Process -Id \$targetPid -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Milliseconds 250
}

if (Test-Path \$stageDir) { Remove-Item \$stageDir -Recurse -Force }
Expand-Archive -Path \$zipPath -DestinationPath \$stageDir -Force

\$nested = Join-Path \$stageDir 'SwarmDrop'
\$sourceRoot = if (Test-Path \$nested) { \$nested } else { \$stageDir }
Copy-Item -Path (Join-Path \$sourceRoot '*') -Destination \$installDir -Recurse -Force

Remove-Item \$stageDir -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item \$zipPath -Force -ErrorAction SilentlyContinue
Start-Process -FilePath \$exePath
''';

    await scriptFile.writeAsString(script, flush: true);
    await Process.start(
      'powershell.exe',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        scriptFile.path,
      ],
      mode: ProcessStartMode.detached,
    );

    onBeforeSelfExit?.call();
    Future<void>.delayed(const Duration(milliseconds: 120), () {
      exit(0);
    });
    return true;
  }

  Future<void> openReleasePage() async {
    final url = latestRelease?.htmlUrl ??
        'https://github.com/$kGitHubOwner/$kGitHubRepo/releases';
    if (Platform.isWindows) {
      await Process.start('cmd', ['/c', 'start', '', url]);
    } else if (Platform.isAndroid) {
      await OpenFilex.open(url);
    }
  }
}
