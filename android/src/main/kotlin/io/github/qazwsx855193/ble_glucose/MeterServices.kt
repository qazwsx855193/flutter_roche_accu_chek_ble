package io.github.qazwsx855193.ble_glucose

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.companion.AssociationInfo
import android.companion.CompanionDeviceService
import android.companion.DevicePresenceEvent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor

/**
 * Bound by the system while an associated meter is near. Meters advertise
 * right after a measurement, so "appeared" means "there is a new reading".
 */
@SuppressLint("NewApi")
class MeterPresenceService : CompanionDeviceService() {
    override fun onDevicePresenceEvent(event: DevicePresenceEvent) {
        if (event.event == DevicePresenceEvent.EVENT_BLE_APPEARED ||
            event.event == DevicePresenceEvent.EVENT_BT_CONNECTED
        ) {
            MeterSyncService.start(this)
        }
    }

    // Android 13 to 15. Some builds also call the String overload; it is
    // ignored there so one appearance starts one read.
    override fun onDeviceAppeared(associationInfo: AssociationInfo) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) return
        MeterSyncService.start(this)
    }

    @Deprecated("Used below Android 13")
    override fun onDeviceAppeared(address: String) = Unit
}

/**
 * A short foreground service that runs the app's Dart entry point (by default
 * `bleGlucoseBackground`) in its own engine, where the app reads the meter
 * and does what it wants with the readings. Dart calls `backgroundDone` when
 * finished; a time limit stops it otherwise.
 *
 * The app can set, as `<meta-data>` in its `<application>`:
 * - `ble_glucose.background_entrypoint`: the Dart function to run;
 * - `ble_glucose.notification_title`: the text of the notification shown
 *   while it runs;
 * - `ble_glucose.notification_channel`: the name of its notification channel
 *   in the system settings.
 */
class MeterSyncService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private val timeLimit = Runnable { stop() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!startAsForeground()) {
            stopSelf()
            return START_NOT_STICKY
        }
        val sinceLast = SystemClock.elapsedRealtime() - lastFinished
        if (instance != null || (lastFinished > 0 && sinceLast < COOLDOWN_MS)) {
            // Already reading, or the meter is still advertising the reading
            // just taken: nothing new to get.
            if (instance == null) stop()
            return START_NOT_STICKY
        }
        instance = this
        main.postDelayed(timeLimit, MAX_RUN_MS)
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(applicationContext)
            loader.ensureInitializationCompleteAsync(applicationContext, null, main) {
                if (instance !== this) return@ensureInitializationCompleteAsync
                val e = FlutterEngine(applicationContext)
                engine = e
                e.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(
                        loader.findAppBundlePath(),
                        setting(KEY_ENTRYPOINT, DEFAULT_ENTRYPOINT),
                    ),
                )
            }
        } catch (e: Exception) {
            stop()
        }
        return START_NOT_STICKY
    }

    private fun startAsForeground(): Boolean {
        val nm = getSystemService(NotificationManager::class.java) ?: return false
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    setting(KEY_CHANNEL, DEFAULT_CHANNEL),
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
        }
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setContentTitle(setting(KEY_TITLE, DEFAULT_TITLE))
            .setOngoing(true)
            .build()
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            true
        } catch (e: Exception) {
            // Not allowed to start from the background (no association, no
            // Bluetooth permission): the manual read still works.
            false
        }
    }

    /** A `<meta-data>` value of the app's `<application>`, or [default]. */
    private fun setting(key: String, default: String): String = try {
        val info = packageManager.getApplicationInfo(packageName, PackageManager.GET_META_DATA)
        info.metaData?.getString(key)?.takeIf { it.isNotBlank() } ?: default
    } catch (e: Exception) {
        default
    }

    private fun stop() {
        main.removeCallbacks(timeLimit)
        engine?.destroy()
        engine = null
        if (instance === this) {
            instance = null
            lastFinished = SystemClock.elapsedRealtime()
        }
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        if (instance === this) stop()
        super.onDestroy()
    }

    companion object {
        private const val KEY_ENTRYPOINT = "ble_glucose.background_entrypoint"
        private const val KEY_TITLE = "ble_glucose.notification_title"
        private const val KEY_CHANNEL = "ble_glucose.notification_channel"
        private const val DEFAULT_ENTRYPOINT = "bleGlucoseBackground"
        private const val DEFAULT_TITLE = "Reading glucose meter"
        private const val DEFAULT_CHANNEL = "Glucose meter"
        private const val CHANNEL_ID = "glucose_meter"
        private const val NOTIFICATION_ID = 4318
        private const val MAX_RUN_MS = 3 * 60_000L
        private const val COOLDOWN_MS = 60_000L

        private var instance: MeterSyncService? = null
        private var lastFinished = 0L

        fun start(context: Context) {
            try {
                context.startForegroundService(Intent(context, MeterSyncService::class.java))
            } catch (e: Exception) {
                // Background start refused; the next appearance or a manual
                // read picks the reading up.
            }
        }

        /** Called through the plugin by the background engine's Dart code. */
        fun dartFinished() {
            val service = instance ?: return
            // Not inside the engine's own method call.
            service.main.post { service.stop() }
        }
    }
}
