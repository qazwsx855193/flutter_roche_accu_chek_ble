package io.github.qazwsx855193.ble_glucose

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanFilter
import android.companion.AssociationInfo
import android.companion.AssociationRequest
import android.companion.BluetoothLeDeviceFilter
import android.companion.CompanionDeviceManager
import android.companion.ObservingDevicePresenceRequest
import android.content.Context
import android.content.Intent
import android.content.IntentSender
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.PluginRegistry
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Talks to an already paired Bluetooth glucose meter over the standard
 * Glucose Profile (service 0x1808). Read-only: the only things written to the
 * meter are the subscriptions (CCCD) and a "report stored records" request;
 * records are never deleted.
 *
 * The bytes are handed to Dart unparsed, so the parsing can be tested there.
 */
class BleGlucosePlugin :
    FlutterPlugin,
    MethodCallHandler,
    ActivityAware,
    PluginRegistry.RequestPermissionsResultListener,
    PluginRegistry.ActivityResultListener {

    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private val main = Handler(Looper.getMainLooper())
    private var activity: ActivityPluginBinding? = null
    private var pendingPermission: Result? = null
    private var pendingAssociation: Result? = null
    private var session: ReadSession? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        session?.finish("detached")
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        binding.addRequestPermissionsResultListener(this)
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activity?.removeRequestPermissionsResultListener(this)
        activity?.removeActivityResultListener(this)
        activity = null
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "hasPermission" -> result.success(hasPermission())
            "requestPermission" -> requestPermission(result)
            "bondedDevices" -> bondedDevices(result)
            "readRecords" -> readRecords(call, result)
            "companionSupported" -> result.success(companionManager() != null)
            "associations" -> result.success(associations())
            "associate" -> associate(call, result)
            "disassociate" -> disassociate(call, result)
            "backgroundDone" -> {
                MeterSyncService.dartFinished()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    // --- Waking up when the meter is near -----------------------------------
    //
    // The meter is associated with the app through CompanionDeviceManager; the
    // system then binds MeterPresenceService whenever the meter advertises
    // (right after a measurement), which runs one read in the background.

    /** Null below Android 13 or without companion device support. */
    private fun companionManager(): CompanionDeviceManager? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return null
        if (!context.packageManager.hasSystemFeature(PackageManager.FEATURE_COMPANION_DEVICE_SETUP)) return null
        return context.getSystemService(CompanionDeviceManager::class.java)
    }

    @SuppressLint("NewApi")
    private fun associations(): List<String> =
        companionManager()?.myAssociations?.mapNotNull { it.deviceMacAddress?.toString()?.uppercase() } ?: emptyList()

    @SuppressLint("NewApi")
    private fun findAssociation(cdm: CompanionDeviceManager, address: String): AssociationInfo? =
        cdm.myAssociations.firstOrNull { it.deviceMacAddress?.toString().equals(address, ignoreCase = true) }

    @SuppressLint("NewApi", "MissingPermission")
    private fun associate(call: MethodCall, result: Result) {
        val address = call.argument<String>("address")?.uppercase()
        val cdm = companionManager()
        val act = activity?.activity
        when {
            address == null -> result.error("bad_args", "address is required", null)
            cdm == null -> result.error("unsupported", "Companion devices need Android 13 or later", null)
            act == null -> result.error("no_activity", "The app is not in the foreground", null)
            pendingAssociation != null -> result.error("busy", "An association is already pending", null)
            else -> {
                findAssociation(cdm, address)?.let {
                    observe(cdm, it)
                    result.success(true)
                    return
                }
                val filter = BluetoothLeDeviceFilter.Builder()
                    .setScanFilter(ScanFilter.Builder().setDeviceAddress(address).build())
                    .build()
                val request = AssociationRequest.Builder()
                    .addDeviceFilter(filter)
                    .setSingleDevice(true)
                    .build()
                pendingAssociation = result
                cdm.associate(request, context.mainExecutor, object : CompanionDeviceManager.Callback() {
                    override fun onAssociationPending(intentSender: IntentSender) {
                        try {
                            act.startIntentSenderForResult(intentSender, ASSOCIATE_REQUEST, null, 0, 0, 0)
                        } catch (e: Exception) {
                            completeAssociation(null, e.message ?: "Could not show the dialog")
                        }
                    }

                    override fun onAssociationCreated(associationInfo: AssociationInfo) {
                        observe(cdm, associationInfo)
                        completeAssociation(true, null)
                    }

                    override fun onFailure(error: CharSequence?) {
                        completeAssociation(null, error?.toString() ?: "Association failed")
                    }
                })
            }
        }
    }

    private fun completeAssociation(associated: Boolean?, error: String?) {
        val result = pendingAssociation ?: return
        pendingAssociation = null
        if (error != null) result.error("associate_failed", error, null) else result.success(associated == true)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != ASSOCIATE_REQUEST) return false
        if (resultCode != Activity.RESULT_OK) {
            completeAssociation(false, null)
            return true
        }
        // Usually onAssociationCreated has completed the call already; if it
        // has not, the result carries the association.
        val cdm = companionManager()
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            data?.getParcelableExtra(CompanionDeviceManager.EXTRA_ASSOCIATION, AssociationInfo::class.java)
        } else {
            null
        }
        if (cdm != null && info != null) observe(cdm, info)
        completeAssociation(true, null)
        return true
    }

    @SuppressLint("NewApi")
    private fun observe(cdm: CompanionDeviceManager, info: AssociationInfo) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
                cdm.startObservingDevicePresence(
                    ObservingDevicePresenceRequest.Builder().setAssociationId(info.id).build(),
                )
            } else {
                val address = info.deviceMacAddress?.toString() ?: return
                @Suppress("DEPRECATION")
                cdm.startObservingDevicePresence(address)
            }
        } catch (e: Exception) {
            // Without presence the manual read still works.
        }
    }

    @SuppressLint("NewApi")
    private fun disassociate(call: MethodCall, result: Result) {
        val address = call.argument<String>("address")
        val cdm = companionManager()
        val info = if (address == null || cdm == null) null else findAssociation(cdm, address)
        if (cdm != null && info != null) {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
                    cdm.stopObservingDevicePresence(
                        ObservingDevicePresenceRequest.Builder().setAssociationId(info.id).build(),
                    )
                } else {
                    @Suppress("DEPRECATION")
                    info.deviceMacAddress?.let { cdm.stopObservingDevicePresence(it.toString()) }
                }
            } catch (e: Exception) {
                // Disassociating below stops it anyway.
            }
            cdm.disassociate(info.id)
        }
        result.success(null)
    }

    // --- Permission -------------------------------------------------------

    private fun hasPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            context.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED

    private fun requestPermission(result: Result) {
        if (hasPermission()) {
            result.success(true)
            return
        }
        val act: Activity? = activity?.activity
        if (act == null || pendingPermission != null) {
            result.success(false)
            return
        }
        pendingPermission = result
        act.requestPermissions(arrayOf(Manifest.permission.BLUETOOTH_CONNECT), PERMISSION_REQUEST)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        pendingPermission?.success(hasPermission())
        pendingPermission = null
        return true
    }

    // --- Paired devices ---------------------------------------------------

    @SuppressLint("MissingPermission")
    private fun bondedDevices(result: Result) {
        if (!hasPermission()) {
            result.error("no_permission", "Bluetooth connect permission not granted", null)
            return
        }
        val adapter = context.getSystemService(BluetoothManager::class.java)?.adapter
        if (adapter == null) {
            result.error("unavailable", "This device has no Bluetooth", null)
            return
        }
        if (!adapter.isEnabled) {
            result.error("bluetooth_off", "Bluetooth is off", null)
            return
        }
        val out = adapter.bondedDevices
            .filter { it.type == BluetoothDevice.DEVICE_TYPE_LE || it.type == BluetoothDevice.DEVICE_TYPE_DUAL }
            .map {
                // The alias is the name the user gave it in the phone's
                // Bluetooth settings (Android 11+); otherwise the device's own.
                val alias = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) it.alias else null
                mapOf("name" to (it.name ?: ""), "alias" to (alias ?: it.name ?: ""), "address" to it.address)
            }
        result.success(out)
    }

    // --- Reading ----------------------------------------------------------

    @SuppressLint("MissingPermission")
    private fun readRecords(call: MethodCall, result: Result) {
        val address = call.argument<String>("address")
        val request = call.argument<ByteArray>("racp")
        val timeoutMs = call.argument<Number>("timeoutMs")?.toLong() ?: DEFAULT_TIMEOUT_MS
        if (address == null || request == null || request.isEmpty()) {
            result.error("bad_args", "address and racp are required", null)
            return
        }
        // Only "report stored records" (1) and "report number of records" (4):
        // never delete (2) or anything else that changes the meter.
        if (request[0].toInt() != OP_REPORT_RECORDS && request[0].toInt() != OP_REPORT_COUNT) {
            result.error("bad_args", "Only read requests are allowed", null)
            return
        }
        if (!hasPermission()) {
            result.error("no_permission", "Bluetooth connect permission not granted", null)
            return
        }
        val adapter = context.getSystemService(BluetoothManager::class.java)?.adapter
        if (adapter == null || !adapter.isEnabled) {
            result.error("bluetooth_off", "Bluetooth is off", null)
            return
        }
        val device = try {
            adapter.getRemoteDevice(address)
        } catch (e: IllegalArgumentException) {
            result.error("bad_args", "Not a Bluetooth address", null)
            return
        }
        // One read per process: the app's engine and the background engine
        // each have their own plugin instance but share the meter.
        if (!reading.compareAndSet(false, true)) {
            result.error("busy", "A read is already running", null)
            return
        }
        val s = ReadSession(device, request, result)
        session = s
        s.start(timeoutMs)
    }

    /** One connection: discover, subscribe, request, collect, disconnect. */
    @SuppressLint("MissingPermission")
    private inner class ReadSession(
        private val device: BluetoothDevice,
        private val request: ByteArray,
        private val result: Result,
    ) : BluetoothGattCallback() {
        private var gatt: BluetoothGatt? = null
        private var done = false
        private val services = mutableListOf<String>()
        private val characteristics = mutableListOf<String>()
        private val measurements = mutableListOf<ByteArray>()
        private val contexts = mutableListOf<ByteArray>()
        private var racpResponse: ByteArray? = null
        private val steps = ArrayDeque<() -> Boolean>()
        private val log = mutableListOf<String>()
        private val timeout = Runnable { finish("timeout") }

        fun start(timeoutMs: Long) {
            note("connect ${device.address}")
            main.postDelayed(timeout, timeoutMs)
            gatt = device.connectGatt(context, false, this, BluetoothDevice.TRANSPORT_LE)
        }

        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            main.post {
                note("state=$newState status=$status")
                if (newState == BluetoothProfile.STATE_CONNECTED) {
                    if (!g.discoverServices()) finish("discover_failed")
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    finish(if (racpResponse != null) null else "disconnected (status $status)")
                }
            }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            main.post {
                note("services status=$status")
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    finish("discover_failed (status $status)")
                    return@post
                }
                for (svc in g.services) {
                    services.add(svc.uuid.toString())
                    for (ch in svc.characteristics) characteristics.add("${svc.uuid}/${ch.uuid}")
                }
                val glucose = g.getService(GLUCOSE_SERVICE)
                if (glucose == null) {
                    finish("no_glucose_service")
                    return@post
                }
                val measurement = glucose.getCharacteristic(MEASUREMENT)
                val mealContext = glucose.getCharacteristic(CONTEXT)
                val racp = glucose.getCharacteristic(RACP)
                if (measurement == null || racp == null) {
                    finish("missing_characteristics")
                    return@post
                }
                steps.add { subscribe(g, measurement, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) }
                if (mealContext != null) {
                    steps.add { subscribe(g, mealContext, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) }
                }
                steps.add { subscribe(g, racp, BluetoothGattDescriptor.ENABLE_INDICATION_VALUE) }
                steps.add { write(g, racp, request) }
                next()
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) {
            main.post {
                note("cccd ${d.characteristic.uuid} status=$status")
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    finish("subscribe_failed (status $status)")
                } else {
                    next()
                }
            }
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            main.post {
                note("racp write status=$status")
                if (status != BluetoothGatt.GATT_SUCCESS) finish("request_failed (status $status)")
            }
        }

        @Deprecated("Used below Android 13")
        override fun onCharacteristicChanged(g: BluetoothGatt, ch: BluetoothGattCharacteristic) {
            @Suppress("DEPRECATION")
            received(ch.uuid, ch.value?.copyOf() ?: ByteArray(0))
        }

        override fun onCharacteristicChanged(
            g: BluetoothGatt,
            ch: BluetoothGattCharacteristic,
            value: ByteArray,
        ) = received(ch.uuid, value.copyOf())

        private fun received(uuid: UUID, value: ByteArray) {
            main.post {
                when (uuid) {
                    MEASUREMENT -> measurements.add(value)
                    CONTEXT -> contexts.add(value)
                    RACP -> {
                        note("racp ${value.joinToString("") { "%02x".format(it) }}")
                        // 0x06 = response code (end of transfer), 0x05 = count.
                        if (value.isNotEmpty() && (value[0].toInt() == 6 || value[0].toInt() == 5)) {
                            racpResponse = value
                            finish(null)
                        }
                    }
                }
            }
        }

        /** Runs the next queued GATT operation; its callback calls this again. */
        private fun next() {
            val step = steps.removeFirstOrNull() ?: return
            if (!step()) finish("gatt_busy")
        }

        private fun subscribe(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray): Boolean {
            g.setCharacteristicNotification(ch, true)
            val cccd = ch.getDescriptor(CCCD) ?: return false
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                g.writeDescriptor(cccd, value) == BluetoothGatt.GATT_SUCCESS
            } else {
                @Suppress("DEPRECATION")
                cccd.value = value
                @Suppress("DEPRECATION")
                g.writeDescriptor(cccd)
            }
        }

        private fun write(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray): Boolean {
            val type = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                g.writeCharacteristic(ch, value, type) == BluetoothGatt.GATT_SUCCESS
            } else {
                @Suppress("DEPRECATION")
                ch.value = value
                ch.writeType = type
                @Suppress("DEPRECATION")
                g.writeCharacteristic(ch)
            }
        }

        private fun note(line: String) {
            log.add(line)
        }

        fun finish(error: String?) {
            if (done) return
            done = true
            main.removeCallbacks(timeout)
            gatt?.let {
                it.disconnect()
                it.close()
            }
            gatt = null
            session = null
            reading.set(false)
            result.success(
                mapOf(
                    "error" to error,
                    "services" to services,
                    "characteristics" to characteristics,
                    "measurements" to measurements,
                    "contexts" to contexts,
                    "racp" to racpResponse,
                    "log" to log,
                ),
            )
        }
    }

    companion object {
        private const val CHANNEL = "ble_glucose"
        private const val PERMISSION_REQUEST = 4318
        private const val DEFAULT_TIMEOUT_MS = 45_000L
        private const val OP_REPORT_RECORDS = 1
        private const val OP_REPORT_COUNT = 4
        private const val ASSOCIATE_REQUEST = 4319

        private val reading = AtomicBoolean(false)

        private fun uuid16(short: Int): UUID =
            UUID.fromString("%08x-0000-1000-8000-00805f9b34fb".format(short))

        val GLUCOSE_SERVICE: UUID = uuid16(0x1808)
        val MEASUREMENT: UUID = uuid16(0x2A18)
        val CONTEXT: UUID = uuid16(0x2A34)
        val RACP: UUID = uuid16(0x2A52)
        val CCCD: UUID = uuid16(0x2902)
    }
}
