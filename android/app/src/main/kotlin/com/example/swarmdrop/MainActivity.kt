package com.example.swarmdrop

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var multicastLock: WifiManager.MulticastLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var bgChannel: MethodChannel? = null
    private var isShuttingDown = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.example.swarmdrop/background"
        )
        bgChannel = channel

        SwarmDropForegroundService.onStopRequested = {
            runOnUiThread {
                bgChannel?.invokeMethod("onBackgroundStopped", null)
            }
        }
        SwarmDropForegroundService.onTaskRemovedCallback = {
            runOnUiThread {
                shutdownAppCompletely()
            }
        }

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "syncBackgroundState" -> {
                    val backgroundEnabled = call.argument<Boolean>("backgroundEnabled") ?: false
                    val hasActive = call.argument<Boolean>("hasActiveTransfers") ?: false
                    val summary = call.argument<String>("summary") ?: ""
                    syncForegroundService(backgroundEnabled, hasActive, summary)
                    result.success(null)
                }
                "requestNotificationPermission" -> {
                    requestNotificationPermissionIfNeeded()
                    result.success(null)
                }
                "getDeviceModel" -> {
                    val model = Build.MODEL?.trim() ?: ""
                    result.success(model)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        acquireLocks()
    }

    override fun onResume() {
        super.onResume()
        acquireLocks()
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001)
            }
        }
    }

    private fun syncForegroundService(
        backgroundEnabled: Boolean,
        hasActive: Boolean,
        summary: String
    ) {
        try {
            val intent = Intent(this, SwarmDropForegroundService::class.java)
            if (backgroundEnabled || hasActive) {
                intent.action = SwarmDropForegroundService.ACTION_UPDATE
                intent.putExtra(
                    SwarmDropForegroundService.EXTRA_TITLE,
                    if (hasActive) "SwarmDrop Transferring" else "SwarmDrop Background Active"
                )
                intent.putExtra(
                    SwarmDropForegroundService.EXTRA_TEXT,
                    summary.ifBlank { "Ready to send and receive files" }
                )
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    startForegroundService(intent)
                } else {
                    startService(intent)
                }
            } else {
                stopService(intent)
            }
        } catch (_: Exception) {
        }
    }

    private fun acquireLocks() {
        try {
            val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            if (multicastLock == null || multicastLock?.isHeld != true) {
                multicastLock = wifiManager.createMulticastLock("SwarmDropMulticastLock").apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }
            if (wifiLock == null || wifiLock?.isHeld != true) {
                @Suppress("DEPRECATION")
                wifiLock = wifiManager.createWifiLock(
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF,
                    "SwarmDropWifiLock"
                ).apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }
    }

    private fun shutdownAppCompletely() {
        if (isShuttingDown) return
        isShuttingDown = true
        try {
            bgChannel?.invokeMethod("onAppClosed", null)
        } catch (_: Exception) {
        }
        try {
            stopService(Intent(this, SwarmDropForegroundService::class.java))
        } catch (_: Exception) {
        }
        releaseLocks()
        Handler(Looper.getMainLooper()).postDelayed({
            try {
                finishAndRemoveTask()
            } catch (_: Exception) {
            }
            Process.killProcess(Process.myPid())
        }, 180)
    }

    private fun releaseLocks() {
        try {
            if (multicastLock?.isHeld == true) {
                multicastLock?.release()
            }
            if (wifiLock?.isHeld == true) {
                wifiLock?.release()
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }
    }

    override fun onDestroy() {
        SwarmDropForegroundService.onStopRequested = null
        SwarmDropForegroundService.onTaskRemovedCallback = null
        val closing = isFinishing && !isChangingConfigurations
        if (closing) {
            try {
                bgChannel?.invokeMethod("onAppClosed", null)
            } catch (_: Exception) {
            }
            try {
                stopService(Intent(this, SwarmDropForegroundService::class.java))
            } catch (_: Exception) {
            }
        }
        releaseLocks()
        super.onDestroy()
        if (closing && !isShuttingDown) {
            isShuttingDown = true
            Handler(Looper.getMainLooper()).postDelayed({
                Process.killProcess(Process.myPid())
            }, 180)
        }
    }
}
