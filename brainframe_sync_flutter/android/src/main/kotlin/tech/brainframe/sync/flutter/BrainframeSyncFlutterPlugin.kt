// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

package tech.brainframe.sync.flutter

import android.content.Context
import android.content.pm.PackageManager
import android.net.wifi.WifiManager
import android.os.Build
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * What Android needs around brainframe_sync's own mDNS code: permission to use
 * the local network, and a multicast lock so the phone doesn't drop mDNS
 * packets. The discovery itself runs in Dart.
 */
class BrainframeSyncFlutterPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    PluginRegistry.RequestPermissionsResultListener {

    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private var activity: ActivityPluginBinding? = null
    private var lock: WifiManager.MulticastLock? = null
    private var pendingAccess: MethodChannel.Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        releaseLock()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "requestLocalNetworkAccess" -> requestAccess(result)
            "acquireMulticastLock" -> {
                acquireLock()
                result.success(null)
            }
            "releaseMulticastLock" -> {
                releaseLock()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** Answers "granted" or "denied", asking the user first if needed. */
    private fun requestAccess(result: MethodChannel.Result) {
        if (!needsPermission() || hasPermission()) {
            result.success(GRANTED)
            return
        }
        val binding = activity
        if (binding == null) {
            result.error("noActivity", "Asking for permission needs a visible app", null)
            return
        }
        if (pendingAccess != null) {
            result.error("busy", "Already asking for permission", null)
            return
        }
        pendingAccess = result
        binding.activity.requestPermissions(arrayOf(LOCAL_NETWORK_PERMISSION), REQUEST_CODE)
    }

    /**
     * Android 17 asks the user only for apps that target it. Older targets are
     * given access with the internet permission.
     */
    private fun needsPermission(): Boolean =
        Build.VERSION.SDK_INT >= ANDROID_17 &&
            context.applicationInfo.targetSdkVersion >= ANDROID_17

    private fun hasPermission(): Boolean =
        context.checkSelfPermission(LOCAL_NETWORK_PERMISSION) ==
            PackageManager.PERMISSION_GRANTED

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQUEST_CODE) return false
        val granted = grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED
        pendingAccess?.success(if (granted) GRANTED else DENIED)
        pendingAccess = null
        return true
    }

    private fun acquireLock() {
        if (lock != null) return
        val wifi = context.getSystemService(Context.WIFI_SERVICE) as WifiManager
        lock = wifi.createMulticastLock("brainframe_sync").apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    private fun releaseLock() {
        lock?.let { if (it.isHeld) it.release() }
        lock = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        binding.addRequestPermissionsResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activity?.removeRequestPermissionsResultListener(this)
        activity = null
        // The answer can no longer arrive, so don't leave Dart waiting.
        pendingAccess?.error("noActivity", "The app was closed while asking", null)
        pendingAccess = null
    }

    private companion object {
        const val CHANNEL = "tech.brainframe.sync/discovery"
        const val GRANTED = "granted"
        const val DENIED = "denied"
        const val REQUEST_CODE = 0x6266 // "bf"

        // Not yet named in the SDK this compiles against.
        const val ANDROID_17 = 37
        const val LOCAL_NETWORK_PERMISSION = "android.permission.ACCESS_LOCAL_NETWORK"
    }
}
