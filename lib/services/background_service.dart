import 'dart:io';

import 'package:flutter/services.dart';

/// Platform bridge for keeping SwarmDrop alive when backgrounded or minimized:
///  - Windows: Win32 system tray icon (minimize/close hides to tray)
///  - Android: Foreground dataSync service + notification + WakeLock/WifiLock
class BackgroundPlatformBridge {
  static const MethodChannel _channel =
      MethodChannel('com.example.swarmdrop/background');

  bool _initialized = false;
  void Function()? onUserStoppedFromSystem;
  void Function()? onAppClosed;

  void init({
    void Function()? onUserStoppedFromSystem,
    void Function()? onAppClosed,
  }) {
    this.onUserStoppedFromSystem = onUserStoppedFromSystem;
    this.onAppClosed = onAppClosed;
    if (_initialized) return;
    _initialized = true;
    try {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'onBackgroundStopped') {
          this.onUserStoppedFromSystem?.call();
        } else if (call.method == 'onAppClosed') {
          this.onAppClosed?.call();
        }
      });
    } catch (_) {}
  }

  Future<void> syncState({
    required bool backgroundModeEnabled,
    required bool hasActiveTransfers,
    required int activeCount,
    required String summary,
  }) async {
    if (!Platform.isAndroid && !Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('syncBackgroundState', {
        'backgroundEnabled': backgroundModeEnabled,
        'hasActiveTransfers': hasActiveTransfers,
        'activeCount': activeCount,
        'summary': summary,
      });
    } on MissingPluginException {
      // Safe no-op in headless unit tests or unsupported targets.
    } catch (_) {}
  }

  Future<void> requestNotificationPermissionIfNeeded() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('requestNotificationPermission');
    } on MissingPluginException {
      // Safe no-op in headless unit tests.
    } catch (_) {
      // Safe no-op if notification permission prompt is unavailable.
    }
  }

  Future<String?> getDeviceModel() async {
    if (!Platform.isAndroid) return null;
    try {
      final model = await _channel.invokeMethod<String>('getDeviceModel');
      final trimmed = model?.trim();
      if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    } on MissingPluginException {
      // Safe no-op in headless unit tests.
    } catch (_) {
      // Safe no-op if unavailable.
    }
    return null;
  }
}
