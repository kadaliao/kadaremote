package com.kadaliao.kadaremote.core

/** Header in front of every video shard. */
internal class ShardHeader(
    val frame: Int, val flags: Int, val block: Int, val blocks: Int, val index: Int, val dataCount: Int, val parityCount: Int,
    /** Position of the block's first shard within the frame. */
    val base: Int,
    val frameSize: Int, val captureTime: Int,
) {
    companion object {
        const val SIZE = 25
        const val SEND_TIME_OFFSET = 21

        fun read(r: ByteReader): ShardHeader {
            val frame = r.u32(); val flags = r.u8(); val block = r.u8(); val blocks = r.u8(); val index = r.u8()
            val data = r.u8(); val parity = r.u8(); val base = r.u16(); r.u8()
            val size = r.u32(); val time = r.u32(); r.u32()
            return ShardHeader(frame, flags, block, blocks, index, data, parity, base, size, time)
        }

        /** When the host sent a packet, which the viewer uses to measure queueing. */
        fun sendTime(packet: ByteArray): Int? = if (packet.size < SIZE) null else ByteReader(packet, SEND_TIME_OFFSET).u32()
    }
}

internal data class Nack(val frame: Int, /** 255 asks for the whole frame. */ val block: Int, val index: Int) {
    companion object {
        const val ALL = 255

        fun encode(nacks: List<Nack>): ByteArray = ByteWriter(1 + nacks.size * 6).run {
            u8(minOf(nacks.size, 190))
            for (n in nacks.take(190)) { u32(n.frame); u8(n.block); u8(n.index) }
            toByteArray()
        }
    }
}

class AssembledFrame(val id: Int, private val flags: Int, val captureTime: Int, val data: ByteArray) {
    val isKey: Boolean get() = flags and KEY != 0
    /** The viewer should confirm decoding this frame; it can serve as a long-term reference. */
    val wantsAck: Boolean get() = flags and WANTS_ACK != 0

    companion object {
        const val KEY = 1
        /** Refers only to a long-term reference the viewer confirmed, so it decodes after a loss. */
        const val RECOVERY = 2
        const val WANTS_ACK = 4
    }
}

/** What the viewer needs the host to do so decoding can go on. */
enum class RecoveryNeed { None, Reference, Keyframe }

/** Rebuilds frames from shards and releases them strictly in decodable order. Times are in microseconds. */
internal class FrameAssembler {
    private class Block(val k: Int, val m: Int, val base: Int, shard: Int) {
        val have = BooleanArray(k + m)
        var received = 0
        var parity: ByteArray? = ByteArray(m * shard)
        var done = false
    }

    private class Slot(val flags: Int, val size: Int, val shard: Int, val captureTime: Int, total: Int, blocks: Int, val firstSeen: Long) {
        val data = ByteArray(total * shard)
        val blocks = arrayOfNulls<Block>(blocks)
        var blocksDone = 0
        var lastNack = 0L
        val complete get() = blocksDone == blocks.size
    }

    private val slots = HashMap<Int, Slot>()
    private var next: Int? = null
    private var highest: Int? = null
    private val missingSince = HashMap<Int, Long>()
    private val missingNack = HashMap<Int, Long>()
    private var headBlockedSince: Long? = null
    private var forceKeyframe = false

    class Poll(val nacks: List<Nack>, val need: RecoveryNeed)

    /** Drops everything and waits for a keyframe, after the decoder failed. */
    fun reset() {
        slots.clear()
        missingSince.clear()
        missingNack.clear()
        next = null
        highest = null
        headBlockedSince = null
        forceKeyframe = true
    }

    fun insert(packet: ByteArray, now: Long): List<AssembledFrame> {
        if (packet.size <= ShardHeader.SIZE) return emptyList()
        val h = ShardHeader.read(ByteReader(packet))
        val k = h.dataCount
        val m = h.parityCount
        val shard = packet.size - ShardHeader.SIZE
        if (k !in 1..128 || m > 64 || h.index >= k + m || h.block >= h.blocks || h.frameSize !in 1..(16 shl 20)) return emptyList()
        val total = (h.frameSize + shard - 1) / shard
        if (h.base + k > total) return emptyList()
        next?.let { if (seqDiff(h.frame, it) < 0) return emptyList() }
        note(h.frame, now)

        val slot = slots.getOrPut(h.frame) {
            missingSince.remove(h.frame)
            missingNack.remove(h.frame)
            Slot(h.flags, h.frameSize, shard, h.captureTime, total, h.blocks, now)
        }
        return if (fill(slot, h, packet, shard)) release() else emptyList()
    }

    /** True when this packet completed the frame. */
    private fun fill(slot: Slot, h: ShardHeader, packet: ByteArray, shard: Int): Boolean {
        if (slot.shard != shard || slot.blocks.size != h.blocks || slot.size != h.frameSize) return false
        val k = h.dataCount
        val block = slot.blocks[h.block] ?: Block(k, h.parityCount, h.base, shard).also { slot.blocks[h.block] = it }
        if (block.done || block.k != k || block.m != h.parityCount || block.base != h.base || block.have[h.index]) return false
        block.have[h.index] = true
        block.received++
        if (h.index < k) packet.copyInto(slot.data, (block.base + h.index) * shard, ShardHeader.SIZE)
        else packet.copyInto(block.parity!!, (h.index - k) * shard, ShardHeader.SIZE)
        if (block.received < k) return false
        if (!Fec.decode(slot.data, block.base * shard, k, block.parity!!, block.m, shard, block.have)) return false
        block.done = true
        block.parity = null
        slot.blocksDone++
        return slot.complete
    }

    /** The host says [frame] is the newest one it sent; reveals a loss at the end of a burst. */
    fun noteTail(frame: Int, now: Long) {
        next?.let { if (seqDiff(frame, it) < 0) return }
        note(frame, now)
    }

    private fun note(frame: Int, now: Long) {
        val top = highest
        if (top == null) {
            highest = frame
            if (frame !in slots) missingSince[frame] = now
            return
        }
        if (seqDiff(frame, top) <= 0) return
        // After a huge jump the frames in between are not worth asking for.
        if (seqDiff(frame, top) < 90) {
            var id = top + 1
            while (seqDiff(id, frame) <= 0) { if (id !in slots) missingSince[id] = now; id++ }
        }
        highest = frame
    }

    private fun release(): List<AssembledFrame> {
        val out = ArrayList<AssembledFrame>()
        while (true) {
            val expected = next
            val ready = expected?.let { slots[it] }
            if (ready != null && ready.complete) {
                out += take(expected, ready)
                continue
            }
            // Jump over a gap to the first frame that decodes without it.
            val entry = slots.entries.filter { (_, s) ->
                s.complete && (s.flags and AssembledFrame.KEY != 0 || expected != null && s.flags and AssembledFrame.RECOVERY != 0)
            }.minWithOrNull { a, b -> seqDiff(a.key, b.key) } ?: break
            out += take(entry.key, entry.value)
        }
        if (out.isNotEmpty()) headBlockedSince = null
        return out
    }

    private fun take(id: Int, slot: Slot): AssembledFrame {
        next = id + 1
        if (slot.flags and AssembledFrame.KEY != 0) forceKeyframe = false
        slots.keys.removeAll { seqDiff(it, id) <= 0 }
        missingSince.keys.removeAll { seqDiff(it, id) <= 0 }
        missingNack.keys.removeAll { seqDiff(it, id) <= 0 }
        return AssembledFrame(id, slot.flags, slot.captureTime, if (slot.data.size == slot.size) slot.data else slot.data.copyOf(slot.size))
    }

    /** Call every few milliseconds. Says which shards to ask for again and whether to give up on the gap. */
    fun poll(now: Long, rtt: Long): Poll {
        val retry = maxOf(8_000, rtt + rtt / 4)
        val giveUp = maxOf(100_000, rtt * 3)
        val top = highest ?: return Poll(emptyList(), if (forceKeyframe) RecoveryNeed.Keyframe else RecoveryNeed.None)
        val head = next
        if (head == null) {
            // Nothing decodable yet: repair a keyframe in flight, otherwise ask for one.
            val coming = slots.values.any { it.flags and AssembledFrame.KEY != 0 }
            return Poll(repair(now, retry, top), if (coming) RecoveryNeed.None else RecoveryNeed.Keyframe)
        }
        if (seqDiff(top, head) < 0) { headBlockedSince = null; return Poll(emptyList(), RecoveryNeed.None) }
        val since = headBlockedSince ?: now.also { headBlockedSince = it }
        // Hopelessly behind; keep only what a recovery frame could still use.
        if (slots.size > 180) slots.keys.removeAll { seqDiff(top, it) > 60 }
        val need = if (forceKeyframe) RecoveryNeed.Keyframe else if (now - since > giveUp) RecoveryNeed.Reference else RecoveryNeed.None
        return Poll(repair(now, retry, top), need)
    }

    private fun repair(now: Long, retry: Long, highest: Int): List<Nack> {
        val out = ArrayList<Nack>()
        for ((id, since) in missingSince) {
            // Reordering within a few milliseconds is normal, so wait before asking.
            if (now - since <= SETTLE || missingNack[id]?.let { now - it <= retry } == true) continue
            missingNack[id] = now
            out += Nack(id, Nack.ALL, Nack.ALL)
        }
        for (id in slots.keys.sortedWith(::seqDiff)) {
            if (out.size >= 150) break
            val slot = slots.getValue(id)
            if (slot.complete || now - slot.firstSeen <= SETTLE || slot.lastNack != 0L && now - slot.lastNack <= retry) continue
            // The newest frame may simply still be arriving.
            if (id == highest && now - slot.firstSeen < 25_000) continue
            slot.lastNack = now
            for ((b, block) in slot.blocks.withIndex()) {
                if (block == null) { out += Nack(id, Nack.ALL, Nack.ALL); break }
                if (!block.done) for (i in 0 until block.k) if (!block.have[i]) out += Nack(id, b, i)
            }
        }
        return out
    }

    private companion object { const val SETTLE = 4_000L }
}

/** Sent by the viewer several times a second. */
internal class Feedback(
    val receivedKbps: Int, /** Packets that never arrived, per thousand. */ val lossPermille: Int,
    /** How much longer packets take than the best recent ones, in milliseconds. */ val queueDelay: Int,
    val rtt: Int, val need: RecoveryNeed, /** Decoded frames that may serve as long-term references. */ val decoded: List<Int>,
) {
    fun encode(): ByteArray = ByteWriter().run {
        u32(receivedKbps); u16(lossPermille.coerceIn(0, 0xffff)); u16(queueDelay.coerceIn(0, 0xffff)); u16(rtt.coerceIn(0, 0xffff)); u8(need.ordinal)
        val ids = decoded.takeLast(16)
        u8(ids.size)
        ids.forEach(::u32)
        toByteArray()
    }
}

/** Turns arriving packets into loss, rate and delay figures. */
internal class ReceiveMeter {
    class Report(val kbps: Int, val lossPermille: Int, val queueDelay: Int)

    private var bytes = 0L
    private var packets = 0
    private var firstNumber: Long? = null
    private var highestNumber = 0L
    private val delays = ArrayList<Int>()
    /**
     * Expected and received counts of the last reports. One report alone may cover a
     * handful of packets, where a single loss looks like a disaster.
     */
    private val recent = ArrayDeque<Pair<Int, Int>>()
    private var windowStart = 0L
    /** Lowest delay per second for the last ten seconds. */
    private val floors = ArrayDeque<Int>()
    private var floorSecond = 0L

    fun received(number: Long, size: Int) {
        bytes += size
        packets++
        if (firstNumber == null) firstNumber = number
        highestNumber = maxOf(highestNumber, number)
    }

    fun video(packet: ByteArray, now: Long) {
        ShardHeader.sendTime(packet)?.let { delays += now.toInt() - it }
    }

    fun report(now: Long): Report {
        val kbps = (bytes * 8000 / maxOf(1, now - windowStart)).toInt()
        firstNumber?.let { first ->
            if (highestNumber >= first) {
                recent += (highestNumber - first + 1).toInt() to packets
                if (recent.size > 10) recent.removeFirst()
            }
        }
        val expected = recent.sumOf { it.first }
        val loss = if (expected >= 20) maxOf(0, expected - recent.sumOf { it.second }) * 1000 / expected else 0
        val queue = queueDelay(now)
        bytes = 0
        packets = 0
        firstNumber = highestNumber + 1
        delays.clear()
        windowStart = now
        return Report(kbps, loss, queue)
    }

    private fun queueDelay(now: Long): Int {
        if (delays.isEmpty()) return 0
        delays.sort()
        val low = delays[0]
        if (floors.isEmpty() || now - floorSecond > 1_000_000) {
            floors += low
            if (floors.size > 10) floors.removeFirst()
            floorSecond = now
        } else {
            floors[floors.lastIndex] = minOf(floors.last(), low)
        }
        return (delays[delays.size / 2] - floors.min()).coerceAtLeast(0) / 1000
    }
}
