package com.kadaliao.kadaremote.core

import kotlin.math.ceil

/** What the host does to a frame, for tests only. */
internal class PacketizedFrame(id: Int, data: ByteArray, flags: Int, redundancy: Double = 0.0) {
    /** Data shards of every block first, then all parity shards. */
    val packets: List<ByteArray>
    private val dataShards = maxOf(1, (data.size + MAX_SHARD - 1) / MAX_SHARD)
    private val bases = ArrayList<Int>()

    init {
        val shard = maxOf(1, (data.size + dataShards - 1) / dataShards)
        val blocks = (dataShards + MAX_BLOCK - 1) / MAX_BLOCK
        val padded = data.copyOf(shard * dataShards)
        val packets = ArrayList<ByteArray>()
        val parity = ArrayList<ByteArray>()
        var base = 0
        for (b in 0 until blocks) {
            val k = dataShards / blocks + if (b < dataShards % blocks) 1 else 0
            val m = if (redundancy > 0) ceil(k * redundancy).toInt().coerceIn(1, 48) else 0
            bases += base
            fun packet(index: Int, from: ByteArray, at: Int) = ByteWriter(ShardHeader.SIZE + shard).run {
                u32(id); u8(flags); u8(b); u8(blocks); u8(index); u8(k); u8(m); u16(base); u8(0); u32(data.size); u32(9); u32(0)
                bytes(from.copyOfRange(at, at + shard))
                toByteArray()
            }
            for (i in 0 until k) packets += packet(i, padded, (base + i) * shard)
            val extra = Fec.encode(padded, base * shard, k, m, shard)
            for (i in 0 until m) parity += packet(k + i, extra, i * shard)
            base += k
        }
        this.packets = packets + parity
    }

    fun packets(nack: Nack): List<ByteArray> =
        if (nack.block == Nack.ALL) packets.take(dataShards) else listOf(packets[bases[nack.block] + nack.index])

    companion object {
        private const val MAX_SHARD = Wire.MAX_DATAGRAM - DatagramCipher.OVERHEAD - ShardHeader.SIZE
        private const val MAX_BLOCK = 100

        fun stamp(packet: ByteArray, micros: Int): ByteArray = packet.copyOf().also {
            ByteWriter(4).run { u32(micros); toByteArray() }.copyInto(it, ShardHeader.SEND_TIME_OFFSET)
        }
    }
}
