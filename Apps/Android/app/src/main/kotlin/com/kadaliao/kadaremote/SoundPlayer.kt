package com.kadaliao.kadaremote

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Process
import android.util.Log
import com.kadaliao.kadaremote.core.AudioOutput
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Plays the computer's sound beside whatever else is playing, without pausing it. */
class SoundPlayer : AudioOutput {
    @Volatile private var player: Player? = null
    @Volatile private var muted = false

    @Synchronized override fun start() { if (player == null) player = Player().apply { start() } }

    @Synchronized override fun stop() {
        player?.running = false
        player = null
    }

    override fun setMuted(muted: Boolean) { this.muted = muted }
    override fun play(packet: ByteArray) { if (!muted) player?.packets?.offer(packet) }

    private class Player : Thread("kada.sound") {
        val packets = LinkedBlockingQueue<ByteArray>(50)
        @Volatile var running = true

        /** Samples of both channels that the track has not taken yet. */
        private var pending = ShortArray(RATE)
        private var count = 0
        private var written = 0L
        /** Enough is there to hide uneven arrival. */
        private var primed = false

        override fun run() {
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
            while (running) {
                try { play() } catch (e: Exception) {
                    // Android may take a decoder away when another app needs it.
                    Log.w("kada.sound", "sound stopped", e)
                    count = 0
                    written = 0
                    primed = false
                    if (running) sleep(1_000)
                }
            }
        }

        private fun play() {
            var codec: MediaCodec? = null
            var track: AudioTrack? = null
            try {
                codec = decoder()
                track = track()
                track.play()
                val info = MediaCodec.BufferInfo()
                while (running) {
                    packets.poll(10, TimeUnit.MILLISECONDS)?.let { packet ->
                        val index = codec.dequeueInputBuffer(5_000)
                        if (index >= 0) {
                            codec.getInputBuffer(index)!!.apply { clear(); put(packet) }
                            codec.queueInputBuffer(index, 0, packet.size, 0, 0)
                        }
                    }
                    while (true) {
                        val index = codec.dequeueOutputBuffer(info, 0)
                        if (index == MediaCodec.INFO_TRY_AGAIN_LATER) break
                        if (index < 0) continue
                        val sound = codec.getOutputBuffer(index)!!.order(ByteOrder.nativeOrder())
                        sound.position(info.offset).limit(info.offset + info.size)
                        append(sound)
                        codec.releaseOutputBuffer(index, false)
                    }
                    pass(track)
                }
            } finally {
                codec?.release()
                track?.release()
            }
        }

        private fun append(sound: ByteBuffer) {
            val samples = sound.asShortBuffer()
            val n = samples.remaining()
            if (count + n > pending.size) pending = pending.copyOf((count + n) * 2)
            samples.get(pending, count, n)
            count += n
        }

        private fun pass(track: AudioTrack) {
            // Both count up to 32 bits and start again.
            val queued = (written.toInt() - track.playbackHeadPosition).coerceAtLeast(0)
            if (primed && queued == 0 && count == 0) primed = false
            if (!primed && count / 2 >= CUSHION) primed = true
            // Clocks drift, and a stalled network delivers everything at once.
            val late = queued + count / 2
            if (late > 3 * CUSHION) drop(minOf(count, (late - 2 * CUSHION) * 2))
            if (!primed || count == 0) return
            val n = track.write(pending, 0, count, AudioTrack.WRITE_NON_BLOCKING)
            if (n < 0) throw IllegalStateException("write: $n")
            written += n / 2
            drop(n)
        }

        private fun drop(n: Int) {
            pending.copyInto(pending, 0, n, count)
            count -= n
        }

        private fun decoder(): MediaCodec {
            fun number(v: Long) = ByteBuffer.allocate(8).order(ByteOrder.nativeOrder()).putLong(v).apply { flip() }
            // What stands at the beginning of an Opus file: version 1, two channels, nothing to skip, 48 kHz.
            val head = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN)
                .put("OpusHead".toByteArray()).put(1).put(2).putShort(0).putInt(RATE).putShort(0).put(0).apply { flip() }
            val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, RATE, 2).apply {
                setByteBuffer("csd-0", head)
                setByteBuffer("csd-1", number(0))
                setByteBuffer("csd-2", number(0))
                setInteger(MediaFormat.KEY_PRIORITY, 0)
            }
            val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
            try {
                codec.configure(format, null, null, 0)
                codec.start()
            } catch (e: Exception) {
                codec.release()
                throw e
            }
            return codec
        }

        private fun track(): AudioTrack {
            val format = AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(RATE).setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build()
            val least = AudioTrack.getMinBufferSize(RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
            return AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
                .setAudioFormat(format).setTransferMode(AudioTrack.MODE_STREAM).setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                .setBufferSizeInBytes(maxOf(least, RATE / 25 * 4)).build()
        }
    }

    private companion object {
        const val RATE = 48_000
        /** Frames that are collected before the sound begins: 60 ms. */
        const val CUSHION = 2_880
    }
}
