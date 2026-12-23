package com.zach.shadowcasttv

import android.app.Activity
import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Bundle
import android.util.Log
import android.view.WindowManager
import android.widget.TextView
import java.io.DataInputStream
import java.net.NetworkInterface
import java.net.ServerSocket
import kotlin.concurrent.thread

/**
 * M6.0 skeleton: advertise _shadowcast._tcp over mDNS, accept one TCP
 * connection, read length-prefixed packets and log/count them.
 * Packet format: [type:1][ptsUs:8][flags:1][length:4][payload]
 * No decode yet — M6.1 adds MediaCodec.
 */
class MainActivity : Activity() {
    private lateinit var status: TextView
    private var nsd: NsdManager? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    @Volatile private var running = true

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        status = TextView(this).apply {
            textSize = 28f
            setTextColor(0xFFFFFFFF.toInt())
            setBackgroundColor(0xFF000000.toInt())
            setPadding(64, 64, 64, 64)
        }
        setContentView(status)
        show("ShadowCast TV M6.0\nstarting…")
        startServer()
    }

    private fun show(msg: String) {
        runOnUiThread { status.text = msg }
        Log.i("ShadowCastTV", msg)
    }

    private fun localIp(): String {
        for (iface in NetworkInterface.getNetworkInterfaces()) {
            for (addr in iface.inetAddresses) {
                if (!addr.isLoopbackAddress && addr.hostAddress?.contains('.') == true) {
                    return addr.hostAddress!!
                }
            }
        }
        return "unknown"
    }

    private fun startServer() {
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        multicastLock = wifi.createMulticastLock("shadowcast").apply {
            setReferenceCounted(true); acquire()
        }
        thread(name = "shadowcast-server") {
            try {
                val server = ServerSocket(0)
                val port = server.localPort
                registerService(port)
                show("ShadowCast TV M6.0\nwaiting for iPhone\nIP ${localIp()}  port $port\nservice _shadowcast._tcp")
                while (running) {
                    val socket = server.accept()
                    socket.tcpNoDelay = true
                    show("connected: ${socket.inetAddress.hostAddress}\nreading packets…")
                    handleClient(socket)
                    show("disconnected\nwaiting for iPhone\nIP ${localIp()}  port $port")
                }
            } catch (e: Exception) {
                show("server error: ${e.message}")
            }
        }
    }

    private fun handleClient(socket: java.net.Socket) {
        var packets = 0L
        var bytes = 0L
        var lastReport = System.currentTimeMillis()
        try {
            val input = DataInputStream(socket.getInputStream())
            while (running) {
                val type = input.readByte()
                val ptsUs = input.readLong()
                val flags = input.readByte()
                val length = input.readInt()
                require(length in 0..4_000_000) { "bad length $length" }
                val payload = ByteArray(length)
                input.readFully(payload)
                packets++; bytes += length
                val now = System.currentTimeMillis()
                if (now - lastReport > 1000) {
                    lastReport = now
                    show("connected: ${socket.inetAddress.hostAddress}\npackets $packets  bytes $bytes\nlast type $type pts $ptsUs flags $flags len $length")
                }
            }
        } catch (e: Exception) {
            Log.i("ShadowCastTV", "client ended: ${e.message}")
        } finally {
            try { socket.close() } catch (_: Exception) {}
        }
    }

    private fun registerService(port: Int) {
        val info = NsdServiceInfo().apply {
            serviceName = "ShadowCastTV"
            serviceType = "_shadowcast._tcp"
            setPort(port)
        }
        nsd = getSystemService(Context.NSD_SERVICE) as NsdManager
        nsd?.registerService(info, NsdManager.PROTOCOL_DNS_SD,
            object : NsdManager.RegistrationListener {
                override fun onServiceRegistered(i: NsdServiceInfo) {
                    Log.i("ShadowCastTV", "mDNS registered ${i.serviceName}")
                }
                override fun onRegistrationFailed(i: NsdServiceInfo, e: Int) {
                    show("mDNS registration failed: $e")
                }
                override fun onServiceUnregistered(i: NsdServiceInfo) {}
                override fun onUnregistrationFailed(i: NsdServiceInfo, e: Int) {}
            })
    }

    override fun onDestroy() {
        running = false
        try { multicastLock?.release() } catch (_: Exception) {}
        super.onDestroy()
    }
}
