package com.zach.shadowcasttv

import android.app.Activity
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Bundle
import android.util.Log
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.TextView
import java.io.DataInputStream
import java.net.NetworkInterface
import java.net.ServerSocket
import java.nio.ByteBuffer
import kotlin.concurrent.thread

/**
 * M6.1: native low-latency receiver. mDNS _shadowcast._tcp, TCP
 * packets [type:1][ptsUs:8][flags:1][length:4][payload].
 * type 0 = test, type 2 = raw AAC-LC 48k stereo, type 1 = H.264 Annex B (flags bit0 =
 * keyframe, SPS/PPS in-band on keyframes). MediaCodec decode to
 * Surface, render immediately. No audio yet (M6.2).
 */
class MainActivity : Activity(), SurfaceHolder.Callback {
    private lateinit var status: TextView
    private lateinit var surfaceView: SurfaceView
    @Volatile private var surface: android.view.Surface? = null
    private var nsd: NsdManager? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    @Volatile private var running = true

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val root = FrameLayout(this)
        surfaceView = SurfaceView(this)
        surfaceView.holder.addCallback(this)
        root.addView(surfaceView, FrameLayout.LayoutParams(-1, -1))
        status = TextView(this).apply {
            textSize = 20f
            setTextColor(0xFFFFFFFF.toInt())
            setBackgroundColor(0x66000000)
            setPadding(32, 24, 32, 24)
        }
        root.addView(status, FrameLayout.LayoutParams(-2, -2))
        // Tap anywhere (or press any remote key) toggles the stats
        // overlay. Starts visible for diagnostics.
        root.setOnClickListener {
            status.visibility =
                if (status.visibility == android.view.View.VISIBLE)
                    android.view.View.GONE else android.view.View.VISIBLE
        }
        root.isFocusable = true
        root.isClickable = true
        setContentView(root)
        show("ShadowCast TV M6.4\nstarting…")
        startServer()
    }

    override fun surfaceCreated(holder: SurfaceHolder) { surface = holder.surface }
    override fun surfaceChanged(holder: SurfaceHolder, f: Int, w: Int, h: Int) { surface = holder.surface }
    override fun surfaceDestroyed(holder: SurfaceHolder) { surface = null }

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
                while (running) {
                    show("ShadowCast TV M6.4\nwaiting for iPhone\nIP ${localIp()}  port $port")
                    val socket = server.accept()
                    socket.tcpNoDelay = true
                    show("connected: ${socket.inetAddress.hostAddress}")
                    handleClient(socket)
                }
            } catch (e: Exception) {
                show("server error: ${e.message}")
            }
        }
    }

    /** Split Annex B into NAL units (without start codes). */
    private fun nalUnits(data: ByteArray): List<ByteArray> {
        val starts = mutableListOf<Int>()
        var i = 0
        while (i + 3 < data.size) {
            if (data[i].toInt() == 0 && data[i + 1].toInt() == 0 &&
                (data[i + 2].toInt() == 1 ||
                 (i + 4 < data.size && data[i + 2].toInt() == 0 && data[i + 3].toInt() == 1))) {
                starts.add(i)
                i += 3
            } else i++
        }
        val out = mutableListOf<ByteArray>()
        for (idx in starts.indices) {
            var start = starts[idx] + 3
            if (start < data.size && data[start - 1].toInt() == 0) start++ // 4-byte code
            val end = if (idx + 1 < starts.size) starts[idx + 1] else data.size
            if (end > start) out.add(data.copyOfRange(start, end))
        }
        return out
    }

    private fun handleClient(socket: java.net.Socket) {
        var codec: MediaCodec? = null
        var audioCodec: MediaCodec? = null
        var audioTrack: AudioTrack? = null
        var audioFrames = 0L
        var frames = 0L
        var rendered = 0L
        var lastReport = System.currentTimeMillis()
        val bufferInfo = MediaCodec.BufferInfo()
        try {
            val input = DataInputStream(socket.getInputStream())
            while (running) {
                val type = input.readByte().toInt()
                val ptsUs = input.readLong()
                val flags = input.readByte().toInt()
                val length = input.readInt()
                require(length in 0..4_000_000) { "bad length $length" }
                val payload = ByteArray(length)
                input.readFully(payload)
                if (type == 2) {
                    // M6.2 audio: AAC-LC 48 kHz stereo -> PCM -> AudioTrack.
                    if (audioCodec == null) {
                        val format = MediaFormat.createAudioFormat("audio/mp4a-latm", 48000, 2)
                        // AudioSpecificConfig: AAC-LC, 48 kHz, stereo = 0x1190
                        format.setByteBuffer("csd-0", ByteBuffer.wrap(byteArrayOf(0x11, 0x90.toByte())))
                        audioCodec = MediaCodec.createDecoderByType("audio/mp4a-latm").apply {
                            configure(format, null, null, 0); start()
                        }
                        val minBuf = AudioTrack.getMinBufferSize(48000,
                            AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
                        audioTrack = AudioTrack.Builder()
                            .setAudioAttributes(AudioAttributes.Builder()
                                .setUsage(AudioAttributes.USAGE_MEDIA)
                                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
                            .setAudioFormat(AudioFormat.Builder()
                                .setSampleRate(48000)
                                .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                            .setBufferSizeInBytes(maxOf(minBuf, 8192))
                            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                            .build().apply { play() }
                        show("audio decoder started")
                    }
                    val ac = audioCodec!!
                    val inIdx = ac.dequeueInputBuffer(5_000)
                    if (inIdx >= 0) {
                        val buf = ac.getInputBuffer(inIdx)!!
                        buf.clear(); buf.put(payload)
                        ac.queueInputBuffer(inIdx, 0, payload.size, ptsUs, 0)
                        audioFrames++
                    }
                    while (true) {
                        val outIdx = ac.dequeueOutputBuffer(bufferInfo, 0)
                        if (outIdx >= 0) {
                            val out = ac.getOutputBuffer(outIdx)!!
                            val chunk = ByteArray(bufferInfo.size)
                            out.position(bufferInfo.offset)
                            out.get(chunk)
                            audioTrack?.write(chunk, 0, chunk.size)
                            ac.releaseOutputBuffer(outIdx, false)
                        } else break
                    }
                    continue
                }
                if (type != 1) continue

                if (codec == null) {
                    // Configure from SPS/PPS in first keyframe.
                    if (flags and 1 == 0) continue
                    val nals = nalUnits(payload)
                    val sps = nals.firstOrNull { (it[0].toInt() and 0x1F) == 7 }
                    val pps = nals.firstOrNull { (it[0].toInt() and 0x1F) == 8 }
                    val surf = surface ?: continue
                    val format = MediaFormat.createVideoFormat("video/avc", 1280, 720)
                    if (sps != null) format.setByteBuffer("csd-0",
                        ByteBuffer.wrap(byteArrayOf(0, 0, 0, 1) + sps))
                    if (pps != null) format.setByteBuffer("csd-1",
                        ByteBuffer.wrap(byteArrayOf(0, 0, 0, 1) + pps))
                    try { format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1) } catch (_: Exception) {}
                    codec = MediaCodec.createDecoderByType("video/avc").apply {
                        configure(format, surf, null, 0)
                        start()
                    }
                    show("decoder started")
                }

                val c = codec!!
                // Feed input; drop frame if no buffer quickly (latency > completeness).
                val inIdx = c.dequeueInputBuffer(0)
                if (inIdx >= 0) {
                    val buf = c.getInputBuffer(inIdx)!!
                    buf.clear()
                    buf.put(payload)
                    val codecFlags = if (flags and 1 != 0) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                    c.queueInputBuffer(inIdx, 0, payload.size, ptsUs, codecFlags)
                    frames++
                }
                // M6.4 frame-drop: render only the NEWEST decoded
                // frame; stale ones are released unrendered so delay
                // stays at the floor instead of accumulating.
                var newest = -1
                while (true) {
                    val outIdx = c.dequeueOutputBuffer(bufferInfo, 0)
                    if (outIdx >= 0) {
                        if (newest >= 0) c.releaseOutputBuffer(newest, false)
                        newest = outIdx
                    } else break
                }
                if (newest >= 0) {
                    c.releaseOutputBuffer(newest, true)
                    rendered++
                }
                val now = System.currentTimeMillis()
                if (now - lastReport > 1000) {
                    lastReport = now
                    show("native A/V\nvideo in $frames  rendered $rendered  audio $audioFrames")
                }
            }
        } catch (e: Exception) {
            Log.i("ShadowCastTV", "client ended: ${e.message}")
        } finally {
            try { codec?.stop(); codec?.release() } catch (_: Exception) {}
            try { audioCodec?.stop(); audioCodec?.release() } catch (_: Exception) {}
            try { audioTrack?.stop(); audioTrack?.release() } catch (_: Exception) {}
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

    override fun dispatchKeyEvent(event: android.view.KeyEvent): Boolean {
        if (event.action == android.view.KeyEvent.ACTION_DOWN) {
            status.visibility =
                if (status.visibility == android.view.View.VISIBLE)
                    android.view.View.GONE else android.view.View.VISIBLE
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun onDestroy() {
        running = false
        try { multicastLock?.release() } catch (_: Exception) {}
        super.onDestroy()
    }
}
