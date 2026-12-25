package com.kadaliao.kadaremote.core

import java.io.IOException
import java.net.InetSocketAddress
import java.net.StandardSocketOptions
import java.nio.ByteBuffer
import java.nio.channels.DatagramChannel
import java.nio.channels.Selector
import java.nio.channels.SelectionKey
import java.util.concurrent.ConcurrentLinkedQueue
import kotlin.math.roundToInt

data class SessionStats(
    val rtt: Int = 0,
    /** From capture on the host to decoded here, in milliseconds. */
    val latency: Int = 0,
    val fps: Int = 0,
    val kbps: Int = 0,
    val lossPermille: Int = 0,
    val width: Int = 0,
    val height: Int = 0,
)

/** Decodes and shows frames. All calls come from the media thread. */
interface VideoOutput {
    interface Listener {
        /** Decoded, whether or not it was also shown. From any thread. */
        fun decoded(frame: AssembledFrame, width: Int, height: Int)
        /** Broken off; a keyframe is needed to go on. From any thread. */
        fun failed()
    }

    fun begin(listener: Listener)
    /** False when a keyframe is needed to go on. */
    fun decode(frame: AssembledFrame): Boolean
    fun end()
}

/** Plays Opus packets of 20 ms, 48 kHz, stereo. */
interface AudioOutput {
    fun start()
    fun stop()
    fun setMuted(muted: Boolean)
    /** From the media thread. */
    fun play(packet: ByteArray)
}

/**
 * The media half of a session on the viewer: video, audio, cursor and input over UDP.
 * Everything private lives on a thread of its own.
 */
internal class MediaReceiver(
    private val address: InetSocketAddress, connectionID: Int, keys: SessionKeys,
    private val video: VideoOutput, private val audio: AudioOutput, private val events: Events,
) : VideoOutput.Listener {
    /** Called on the media thread. */
    interface Events {
        fun stats(stats: SessionStats)
        fun cursor(at: UnitPoint, visible: Boolean)
        fun size(width: Int, height: Int)
        /** Nothing arrived for a while (true) or data flows again (false). */
        fun stalled(stalled: Boolean)
        /** There is no way to the host at all. */
        fun failed(why: String)
    }

    private val selector = Selector.open()
    private val channel = DatagramChannel.open()
    private val cipher = DatagramCipher(connectionID, keys.mediaC2H, keys.mediaH2C)
    private val tasks = ConcurrentLinkedQueue<() -> Unit>()
    private val thread = Thread(::run, "kada.media").apply { priority = Thread.MAX_PRIORITY; isDaemon = true }

    private var stopped = false
    private var paused = false
    private val assembler = FrameAssembler()
    private val meter = ReceiveMeter()
    private val input = InputSender()
    private var lastInputSend = 0L
    private var rtt = 50_000L
    private var clockOffset: Int? = null
    private var bestRtt = 1L shl 40
    private var lastPing = 0L
    private var lastFeedback = 0L
    private var need = RecoveryNeed.None
    private val confirmed = ArrayDeque<Int>()
    private var cursorSeq = 0
    private var lastHeard = MonoClock.micros()
    private var stalled = false
    private var width = 0
    private var height = 0
    private var nextSound: Int? = null

    private var frames = 0
    private val latencies = ArrayList<Int>()
    private var statsSince = MonoClock.micros()
    private var lossPeak = 0
    private var kbpsSum = 0L
    private var kbpsCount = 0

    fun start() = thread.start()

    private fun post(task: () -> Unit) {
        tasks += task
        selector.wakeup()
    }

    fun stop() = post {
        if (!stopped) {
            stopped = true
            // Keys and buttons must not stay down on the host.
            input.push(InputEvent.ReleaseAll)
            flushInput(MonoClock.micros(), force = true)
        }
    }

    fun send(events: List<InputEvent>) = post {
        events.forEach(input::push)
        flushInput(MonoClock.micros(), force = false)
    }

    /** Falls silent, so that the host stops sending; for an app nobody sees. */
    fun pause() = post { paused = true }

    fun resume() = post {
        paused = false
        restartVideo()
    }

    private fun restartVideo() {
        video.end()
        video.begin(this)
        assembler.reset()
    }

    private fun run() {
        val buffer = ByteBuffer.allocate(2048)
        video.begin(this)
        try {
            // Not before this thread runs: Android allows no network calls on the main one.
            channel.setOption(StandardSocketOptions.SO_RCVBUF, 4 shl 20)
            // Interactive video: Wi-Fi puts it ahead of ordinary traffic.
            try { channel.setOption(StandardSocketOptions.IP_TOS, 0x88) } catch (_: Exception) {}
            channel.connect(address)
            channel.configureBlocking(false)
            channel.register(selector, SelectionKey.OP_READ)
            while (!stopped) {
                selector.select(5)
                selector.selectedKeys().clear()
                while (true) (tasks.poll() ?: break)()
                while (!stopped) {
                    buffer.clear()
                    // An answer of "unreachable" is thrown here once; the host may be about to come back.
                    val size = try { channel.read(buffer) } catch (_: IOException) { 0 }
                    if (size <= 0) break
                    receive(buffer.array(), size)
                }
                if (!stopped && !paused) tick()
            }
        } catch (e: IOException) {
            events.failed(e.message.orEmpty())
        } finally {
            video.end()
            channel.close()
            selector.close()
        }
    }

    // MARK: Sending

    private fun flushInput(now: Long, force: Boolean) {
        // At most 250 packets a second; events in between collapse into the next one.
        if (!force && now - lastInputSend < 4_000) return
        val packet = input.packet(now, maxOf(20_000, rtt * 5 / 4)) ?: return
        lastInputSend = now
        transmit(DatagramType.Input, packet)
    }

    private fun transmit(type: DatagramType, payload: ByteArray) {
        // Lost like any other packet when the network is away.
        try { channel.write(ByteBuffer.wrap(cipher.seal(type, payload))) } catch (_: IOException) {}
    }

    private fun tick() {
        val now = MonoClock.micros()
        flushInput(now, force = false)

        val poll = assembler.poll(now, rtt)
        need = poll.need
        if (poll.nacks.isNotEmpty()) transmit(DatagramType.Nack, Nack.encode(poll.nacks))

        // Until the first answer, pings also open the path.
        if (now - lastPing > (if (clockOffset == null) 50_000 else 500_000)) {
            lastPing = now
            transmit(DatagramType.Ping, ByteWriter(4).run { u32(now.toInt()); toByteArray() })
        }
        if (now - lastFeedback > (if (need == RecoveryNeed.None) 100_000 else 30_000)) sendFeedback(now)
        if (now - statsSince > 1_000_000) publishStats(now)

        val quiet = now - lastHeard > 2_500_000
        if (quiet != stalled) { stalled = quiet; events.stalled(quiet) }
    }

    private fun sendFeedback(now: Long) {
        lastFeedback = now
        val report = meter.report(now)
        transmit(DatagramType.Feedback, Feedback(report.kbps, report.lossPermille, report.queueDelay, (rtt / 1000).toInt(), need, confirmed.toList()).encode())
        lossPeak = maxOf(lossPeak, report.lossPermille)
        kbpsSum += report.kbps
        kbpsCount++
    }

    private fun publishStats(now: Long) {
        latencies.sort()
        events.stats(SessionStats(
            rtt = ((rtt + 500) / 1000).toInt(), latency = if (latencies.isEmpty()) lastLatency else latencies[latencies.size / 2],
            fps = (frames * 1e6 / (now - statsSince)).roundToInt(), kbps = if (kbpsCount > 0) (kbpsSum / kbpsCount).toInt() else 0,
            lossPermille = lossPeak, width = width, height = height).also { lastLatency = it.latency })
        lossPeak = 0
        frames = 0
        latencies.clear()
        kbpsSum = 0
        kbpsCount = 0
        statsSince = now
    }

    private var lastLatency = 0

    // MARK: Receiving

    private fun receive(datagram: ByteArray, size: Int) {
        val packet = cipher.open(datagram, size) ?: return
        val now = MonoClock.micros()
        lastHeard = now
        meter.received(packet.number, size)
        // Still on its way when the app went to the background.
        if (paused) return
        try { handle(packet.type, packet.payload, now) } catch (_: ShortPacket) {}
    }

    private fun handle(type: DatagramType, payload: ByteArray, now: Long) {
        val r = ByteReader(payload)
        when (type) {
            DatagramType.Video -> {
                meter.video(payload, now)
                for (frame in assembler.insert(payload, now)) if (!video.decode(frame)) { restartVideo(); break }
            }
            DatagramType.VideoTail -> assembler.noteTail(r.u32(), now)
            DatagramType.Audio -> sound(r)
            DatagramType.Cursor -> {
                val seq = r.u32()
                if (seqDiff(seq, cursorSeq) <= 0) return
                cursorSeq = seq
                events.cursor(UnitPoint(r.u16() / 65535.0, r.u16() / 65535.0), r.u8() == 1)
            }
            DatagramType.InputAck -> input.acknowledge(r.u32())
            DatagramType.Pong -> {
                val sent = r.u32()
                val host = r.u32()
                val sample = (now.toInt() - sent).toLong() and 0xffffffffL
                if (sample >= 10_000_000) return
                rtt = if (clockOffset == null) sample else (rtt * 7 + sample) / 8
                // The quickest round trip gives the most accurate clock offset. Let it age, since clocks drift.
                if (sample <= bestRtt + bestRtt / 50) {
                    bestRtt = sample
                    clockOffset = host - (sent + (sample / 2).toInt())
                } else {
                    bestRtt += bestRtt / 100 + 1
                }
            }
            else -> {}
        }
    }

    /** Sequence, length, packet, then a copy of the packet before it, which hides single losses. */
    private fun sound(r: ByteReader) {
        val seq = r.u32()
        val current = r.bytes(r.u16())
        val previous = r.rest()
        val gap = nextSound?.let { seqDiff(seq, it) } ?: 0
        if (gap < 0) return
        if (gap >= 1 && previous.isNotEmpty()) audio.play(previous)
        audio.play(current)
        nextSound = seq + 1
    }

    override fun failed() = post { if (!stopped) restartVideo() }

    override fun decoded(frame: AssembledFrame, width: Int, height: Int) = post {
        frames++
        if (frame.wantsAck) {
            confirmed += frame.id
            if (confirmed.size > 6) confirmed.removeFirst()
        }
        clockOffset?.let { latencies += (MonoClock.micros().toInt() + it - frame.captureTime) / 1000 }
        if (width != this.width || height != this.height) {
            this.width = width
            this.height = height
            events.size(width, height)
        }
    }
}
