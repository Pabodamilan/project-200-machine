package com.project200.machine

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothSocket
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

// Loading Bill printing (lib/receipt_printer.dart): Classic Bluetooth SPP
// to a paired ESC/POS printer (PrintX LQ58 "Qsprinter"). Channel
// "noda/receipt_printer": requestPermissions, isEnabled, pairedDevices,
// print {address, bytes}. Connect -> write -> disconnect per print.
class MainActivity : FlutterActivity() {
    private val channelName = "noda/receipt_printer"
    private val sppUuid: UUID = UUID.fromString("00001101-0000-1000-8000-00805F9B34FB")
    private val permRequestCode = 5801
    private var pendingPermResult: MethodChannel.Result? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestPermissions" -> requestBtPermissions(result)
                    "isEnabled" -> result.success(adapter()?.isEnabled == true)
                    "pairedDevices" -> pairedDevices(result)
                    "print" -> {
                        val address = call.argument<String>("address")
                        val bytes = call.argument<ByteArray>("bytes")
                        if (address == null || bytes == null) {
                            result.error("bad_args", "address and bytes are required", null)
                        } else {
                            printBytes(address, bytes, result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun adapter(): BluetoothAdapter? =
        (getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    // Android 12+ needs runtime BLUETOOTH_CONNECT (and SCAN, declared
    // neverForLocation). Older versions use the install-time BLUETOOTH /
    // BLUETOOTH_ADMIN permissions from the manifest.
    private fun neededPermissions(): Array<String> =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            arrayOf(Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_SCAN)
        } else {
            emptyArray()
        }

    private fun hasPermissions(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        return neededPermissions().all { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
    }

    private fun requestBtPermissions(result: MethodChannel.Result) {
        if (hasPermissions()) {
            result.success(true)
            return
        }
        if (pendingPermResult != null) {
            result.error("busy", "A permission request is already open", null)
            return
        }
        pendingPermResult = result
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            requestPermissions(neededPermissions(), permRequestCode)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == permRequestCode) {
            val ok = grantResults.isNotEmpty() &&
                grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            pendingPermResult?.success(ok)
            pendingPermResult = null
        }
    }

    private fun pairedDevices(result: MethodChannel.Result) {
        val a = adapter()
        if (a == null) {
            result.error("no_bluetooth", "This phone has no Bluetooth", null)
            return
        }
        if (!hasPermissions()) {
            result.error("permission_denied", "Bluetooth permission not granted", null)
            return
        }
        if (!a.isEnabled) {
            result.error("bluetooth_off", "Bluetooth is off", null)
            return
        }
        try {
            val list = a.bondedDevices.map {
                mapOf("name" to (it.name ?: ""), "address" to it.address)
            }
            result.success(list)
        } catch (e: SecurityException) {
            result.error("permission_denied", e.message, null)
        }
    }

    private fun printBytes(address: String, bytes: ByteArray, result: MethodChannel.Result) {
        val a = adapter()
        if (a == null) {
            result.error("no_bluetooth", "This phone has no Bluetooth", null)
            return
        }
        if (!hasPermissions()) {
            result.error("permission_denied", "Bluetooth permission not granted", null)
            return
        }
        if (!a.isEnabled) {
            result.error("bluetooth_off", "Bluetooth is off", null)
            return
        }
        Thread {
            var socket: BluetoothSocket? = null
            try {
                if (a.bondedDevices.none { it.address == address }) {
                    mainHandler.post { result.error("not_paired", "Printer is not paired", null) }
                    return@Thread
                }
                val device = a.getRemoteDevice(address)
                try {
                    a.cancelDiscovery()
                } catch (ignored: SecurityException) {
                }
                var s: BluetoothSocket = device.createRfcommSocketToServiceRecord(sppUuid)
                try {
                    s.connect()
                } catch (first: Exception) {
                    try {
                        s.close()
                    } catch (ignored: Exception) {
                    }
                    s = device.createInsecureRfcommSocketToServiceRecord(sppUuid)
                    s.connect()
                }
                socket = s
                val out = s.outputStream
                var off = 0
                while (off < bytes.size) {
                    val n = minOf(256, bytes.size - off)
                    out.write(bytes, off, n)
                    out.flush()
                    off += n
                    Thread.sleep(30)
                }
                // Give a slow impact printer time to drain its buffer before
                // the link drops.
                Thread.sleep((bytes.size.toLong() * 2).coerceIn(800L, 6000L))
                mainHandler.post { result.success(true) }
            } catch (e: SecurityException) {
                mainHandler.post { result.error("permission_denied", e.message, null) }
            } catch (e: Exception) {
                mainHandler.post {
                    result.error("printer_unavailable", e.message ?: "Could not connect", null)
                }
            } finally {
                try {
                    socket?.close()
                } catch (ignored: Exception) {
                }
            }
        }.start()
    }
}
