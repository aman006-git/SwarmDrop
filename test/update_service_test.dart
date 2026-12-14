import 'package:flutter_test/flutter_test.dart';
import 'package:swarmdrop/services/update_service.dart';

void main() {
  group('Version comparison', () {
    test('parseVersionNumbers handles V1.0, v1.2.3+4, and prereleases', () {
      expect(UpdateService.parseVersionNumbers('V1.0'), equals([1, 0, 0]));
      expect(UpdateService.parseVersionNumbers('v1.0.0'), equals([1, 0, 0]));
      expect(UpdateService.parseVersionNumbers('v1.2.3+4'), equals([1, 2, 3]));
      expect(UpdateService.parseVersionNumbers('V2.1.0-beta'), equals([2, 1, 0]));
    });

    test('isRemoteNewer compares semantic versions accurately', () {
      expect(UpdateService.isRemoteNewer('V1.0', '1.0.0'), isFalse);
      expect(UpdateService.isRemoteNewer('v1.0.0', '1.0.0'), isFalse);
      expect(UpdateService.isRemoteNewer('V1.1', '1.0.0'), isTrue);
      expect(UpdateService.isRemoteNewer('V1.1.1', '1.1.0'), isTrue);
      expect(UpdateService.isRemoteNewer('V1.1.2', '1.1.1'), isTrue);
      expect(UpdateService.isRemoteNewer('v1.0.1', '1.0.0'), isTrue);
      expect(UpdateService.isRemoteNewer('v2.0', '1.9.9'), isTrue);
      expect(UpdateService.isRemoteNewer('V1.0-rc1', '1.0.0'), isFalse);
      expect(UpdateService.isRemoteNewer('V1.0', '1.0.0-rc1'), isTrue);
      expect(UpdateService.isRemoteNewer('v0.9.5', '1.0.0'), isFalse);
    });
  });

  group('AppReleaseInfo & UpdateService', () {
    test('fromGitHubJson selects APK and Windows ZIP assets', () {
      final info = AppReleaseInfo.fromGitHubJson({
        'tag_name': 'V1.0',
        'name': 'SwarmDrop V1.0',
        'body': 'Initial V1.0 release',
        'html_url': 'https://github.com/aman006-git/SwarmDrop/releases/tag/V1.0',
        'assets': [
          {
            'name': 'SwarmDrop-Windows.zip',
            'browser_download_url': 'https://example.com/SwarmDrop-Windows.zip',
            'size': 13690748,
          },
          {
            'name': 'app-release.apk',
            'browser_download_url': 'https://example.com/app-release.apk',
            'size': 56135915,
          },
        ],
      });

      expect(info.tagName, equals('V1.0'));
      expect(info.windowsAssetName, equals('SwarmDrop-Windows.zip'));
      expect(info.windowsAssetUrl, equals('https://example.com/SwarmDrop-Windows.zip'));
      expect(info.androidAssetName, equals('app-release.apk'));
      expect(info.androidAssetUrl, equals('https://example.com/app-release.apk'));

      final withSetup = AppReleaseInfo.fromGitHubJson({
        'tag_name': 'V1.0',
        'assets': [
          {
            'name': 'SwarmDrop-Windows.zip',
            'browser_download_url': 'https://example.com/SwarmDrop-Windows.zip',
            'size': 13690748,
          },
          {
            'name': 'SwarmDrop-Setup.exe',
            'browser_download_url': 'https://example.com/SwarmDrop-Setup.exe',
            'size': 14000000,
          },
          {
            'name': 'app-release.apk',
            'browser_download_url': 'https://example.com/app-release.apk',
            'size': 56135915,
          },
        ],
      });
      expect(withSetup.windowsAssetName, equals('SwarmDrop-Setup.exe'));
      expect(withSetup.windowsAssetUrl, equals('https://example.com/SwarmDrop-Setup.exe'));
    });

    test('checkForUpdates surfaces available release and handles silent offline failures',
        () async {
      final upToDateSvc = UpdateService(
        currentVersion: '1.0.0',
        fetchLatestReleaseOverride: () async => {
          'tag_name': 'V1.0',
          'assets': [],
        },
      );
      await upToDateSvc.checkForUpdates(silent: false);
      expect(upToDateSvc.status, equals(UpdateStatus.upToDate));
      expect(upToDateSvc.hasUpdate, isFalse);

      final newerSvc = UpdateService(
        currentVersion: '1.0.0',
        fetchLatestReleaseOverride: () async => {
          'tag_name': 'V1.1',
          'html_url': 'https://github.com/aman006-git/SwarmDrop/releases/tag/V1.1',
          'assets': [
            {
              'name': 'SwarmDrop-Windows.zip',
              'browser_download_url': 'https://example.com/SwarmDrop-Windows.zip',
              'size': 1024,
            },
          ],
        },
      );
      await newerSvc.checkForUpdates(silent: true);
      expect(newerSvc.status, equals(UpdateStatus.available));
      expect(newerSvc.hasUpdate, isTrue);
      expect(newerSvc.showHomeBanner, isTrue);

      newerSvc.dismissBanner();
      expect(newerSvc.showHomeBanner, isFalse);

      final offlineSvc = UpdateService(
        currentVersion: '1.0.0',
        fetchLatestReleaseOverride: () async => throw Exception('offline'),
      );
      await offlineSvc.checkForUpdates(silent: true);
      expect(offlineSvc.status, equals(UpdateStatus.idle));

      await offlineSvc.checkForUpdates(silent: false);
      expect(offlineSvc.status, equals(UpdateStatus.error));
    });
  });
}
