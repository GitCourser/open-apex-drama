package com.apex.apexduanju

import android.app.UiModeManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * 仅用于应用内更新：查询「安装未知应用」授权状态并跳转授权页。
 * 实际安装仍交给系统安装器（open_filex 拉起）。
 * 另有设备环境通道：区分安卓手机 / 平板与电视 / 盒子（电视遥控模式默认值）。
 */
class MainActivity : FlutterActivity() {
    private companion object {
        const val CHANNEL = "apexduanju/install"
        const val DEVICE_CHANNEL = "apexduanju/device"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "canRequestPackageInstalls" -> result.success(canRequestPackageInstalls())
                    "openInstallSettings" -> result.success(openInstallSettings())
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DEVICE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isTv" -> result.success(isTvEnvironment())
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * 电视类环境判定：Leanback 是 Android TV 认证设备的声明特性；杂牌盒子
     * 没过认证时，UiModeManager 报的 TELEVISION 兜底。两者取 OR。
     */
    private fun isTvEnvironment(): Boolean =
        packageManager.hasSystemFeature(PackageManager.FEATURE_LEANBACK) ||
            (getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager)
                ?.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION

    /** Android 8.0 以下无按应用授权，一律视为已授权。 */
    private fun canRequestPackageInstalls(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
            packageManager.canRequestPackageInstalls()

    /** 打开本应用的「安装未知应用」设置页；无法打开返回 false。 */
    private fun openInstallSettings(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return false
        }
        return try {
            startActivity(
                Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName"),
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            true
        } catch (_: Exception) {
            false
        }
    }
}
