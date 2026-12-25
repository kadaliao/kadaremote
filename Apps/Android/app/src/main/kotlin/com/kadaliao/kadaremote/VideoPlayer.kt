package com.kadaliao.kadaremote

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import com.kadaliao.kadaremote.core.AccessUnit
import com.kadaliao.kadaremote.core.AssembledFrame
import com.kadaliao.kadaremote.core.VideoOutput
import java.nio.ByteBuffer

/**
 * Decodes HEVC straight onto a [Surface]. Frames come from the media thread, the surface
 * from the main thread and buffers from a thread of its own, so everything holds the lock.
 */
class VideoPlayer : VideoOutput {
    private class Decoder(val codec: MediaCodec, val width: Int, val height: Int) {
        val free = ArrayDeque<Int>()
        /** Waiting for a free buffer. */
        val waiting = ArrayDeque<Pair<AssembledFrame, AccessUnit>>()
        val inside = HashMap<Long, AssembledFrame>()
        var count = 0L
    }

    private var listener: VideoOutput.Listener? = null
    private var surface: Surface? = null
    private var decoder: Decoder? = null
    /** Something was thrown away because there was nowhere to show it. */
    private var skipped = false

    @Synchronized fun attach(new: Surface) {
        if (new === surface) return
        release()
        surface = new
        if (skipped) listener?.failed()
    }

    /** The surface is gone when this returns, so nothing may draw on it any more. Another one may have taken its place already. */
    @Synchronized fun detach(old: Surface) {
        if (old !== surface) return
        release()
        surface = null
        skipped = true
    }

    @Synchronized override fun begin(listener: VideoOutput.Listener) {
        this.listener = listener
        skipped = false
    }

    @Synchronized override fun end() {
        listener = null
        release()
    }

    @Synchronized override fun decode(frame: AssembledFrame): Boolean {
        val surface = surface ?: run { skipped = true; return true }
        val unit = AccessUnit.of(frame.data) ?: return false
        try {
            var d = decoder
            if (frame.isKey && (d == null || d.width != unit.width || d.height != unit.height)) {
                release()
                d = start(unit, surface)
            }
            if (d == null) return false
            d.waiting += frame to unit
            feed(d)
            // The decoder has come to a halt; catching up would only make the picture late.
            // One that has not begun yet gets more time, since a new one would be no faster.
            return d.waiting.size < if (d.count == 0L) 240 else 60
        } catch (e: Exception) {
            Log.w(TAG, "cannot decode", e)
            release()
            return false
        }
    }

    private fun start(unit: AccessUnit, surface: Surface): Decoder {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, unit.width, unit.height).apply {
            setByteBuffer("csd-0", ByteBuffer.wrap(unit.data, 0, unit.header).slice())
            // Sharp still pictures are large.
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(2 shl 20, unit.width * unit.height))
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            // Decoders of older versions ignore what they do not know.
            setInteger("low-latency", 1)
        }
        val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC)
        try {
            codec.setCallback(Callback(), callbacks)
            codec.configure(format, surface, null, 0)
            codec.start()
        } catch (e: Exception) {
            codec.release()
            throw e
        }
        Log.i(TAG, "${codec.name} ${unit.width}×${unit.height}")
        return Decoder(codec, unit.width, unit.height).also { decoder = it }
    }

    private fun release() {
        val old = decoder ?: return
        decoder = null
        try { old.codec.stop() } catch (_: IllegalStateException) {}
        old.codec.release()
    }

    private fun feed(d: Decoder) {
        while (d.free.isNotEmpty() && d.waiting.isNotEmpty()) {
            val index = d.free.removeFirst()
            val (frame, unit) = d.waiting.removeFirst()
            val time = ++d.count
            d.inside[time] = frame
            d.codec.getInputBuffer(index)!!.apply { clear(); put(unit.data) }
            d.codec.queueInputBuffer(index, 0, unit.data.size, time, if (frame.isKey) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
        }
    }

    private inner class Callback : MediaCodec.Callback() {
        /** Calls may still arrive after a decoder has been replaced. */
        private fun with(codec: MediaCodec, use: (Decoder) -> Unit): Unit = synchronized(this@VideoPlayer) {
            val d = decoder?.takeIf { it.codec === codec } ?: return
            try { use(d) } catch (e: Exception) { fail(e) }
        }

        private fun fail(e: Exception) {
            Log.w(TAG, "decoder failed", e)
            release()
            listener?.failed()
        }

        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) = with(codec) { it.free += index; feed(it) }

        override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) = with(codec) { d ->
            // With a time given, the display skips a frame when a newer one is there as well.
            codec.releaseOutputBuffer(index, System.nanoTime())
            d.inside.remove(info.presentationTimeUs)?.let { listener?.decoded(it, d.width, d.height) }
        }

        override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) = with(codec) { fail(e) }
        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {}
    }

    private companion object {
        const val TAG = "kada.video"
        val callbacks = Handler(HandlerThread("kada.decoder", android.os.Process.THREAD_PRIORITY_DISPLAY).apply { start() }.looper)
    }
}
