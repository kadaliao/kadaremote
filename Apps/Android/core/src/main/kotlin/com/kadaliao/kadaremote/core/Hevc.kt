package com.kadaliao.kadaremote.core

/**
 * One frame the way Android's decoders want it. The host sends what VideoToolbox makes:
 * the parameter sets in front of keyframes, then units with their length ahead of them.
 */
class AccessUnit(
    /** Units separated by start codes; a keyframe begins with its parameter sets. */
    val data: ByteArray,
    /** How much of [data] the parameter sets are; 0 for any other frame. */
    val header: Int,
    /** Known for keyframes. */
    val width: Int, val height: Int,
) {
    companion object {
        /** Null when the frame makes no sense. */
        fun of(frame: ByteArray): AccessUnit? = try { parse(frame) } catch (_: ShortPacket) { null }

        private fun parse(frame: ByteArray): AccessUnit? {
            val r = ByteReader(frame)
            val out = ByteWriter(frame.size + 32)
            var size: Pair<Int, Int>? = null
            val sets = r.u8()
            repeat(sets) {
                val set = r.bytes(r.u16())
                out.startCode()
                out.bytes(set)
                if (set.isNotEmpty() && (set[0].toInt() shr 1) and 0x3f == SPS) size = pictureSize(set)
            }
            if (sets > 0 && size == null) return null
            val header = out.size
            while (r.remaining > 0) {
                val length = Integer.reverseBytes(r.u32())
                out.startCode()
                out.bytes(r.bytes(length))
            }
            return if (out.size == header) null else AccessUnit(out.toByteArray(), header, size?.first ?: 0, size?.second ?: 0)
        }

        private fun ByteWriter.startCode() { u8(0); u8(0); u8(0); u8(1) }

        private const val SPS = 33

        /** Reads as much of a sequence parameter set as it takes to know the size of the picture. */
        fun pictureSize(sps: ByteArray): Pair<Int, Int>? {
            val b = Bits(sps)
            b.skip(16 + 4)
            val layers = b.read(3)
            b.skip(1)
            b.skip(88 + 8)  // General profile, tier and level.
            if (layers > 0) {
                val present = List(layers) { b.read(1) to b.read(1) }
                b.skip(2 * (8 - layers))
                for ((profile, level) in present) b.skip(profile * 88 + level * 8)
            }
            b.exp()
            val chroma = b.exp()
            if (chroma == 3) b.skip(1)
            var width = b.exp()
            var height = b.exp()
            if (b.read(1) == 1) {
                val across = if (chroma == 1 || chroma == 2) 2 else 1
                val down = if (chroma == 1) 2 else 1
                width -= across * (b.exp() + b.exp())
                height -= down * (b.exp() + b.exp())
            }
            return if (width in 1..16384 && height in 1..16384) width to height else null
        }
    }

    private class Bits(unit: ByteArray) {
        /** Without the bytes that only keep start codes from appearing inside. */
        private val data = ByteWriter(unit.size).run {
            for (i in unit.indices) if (!(i >= 2 && unit[i] == 3.toByte() && unit[i - 1] == 0.toByte() && unit[i - 2] == 0.toByte())) u8(unit[i].toInt())
            toByteArray()
        }
        private var at = 0

        fun skip(n: Int) { at += n }
        fun read(n: Int): Int {
            var v = 0
            repeat(n) {
                if (at shr 3 >= data.size) throw ShortPacket()
                v = v shl 1 or (data[at shr 3].toInt() shr (7 - (at and 7)) and 1)
                at++
            }
            return v
        }

        fun exp(): Int {
            var zeros = 0
            while (read(1) == 0) if (++zeros > 30) throw ShortPacket()
            return (1 shl zeros) - 1 + read(zeros)
        }
    }
}
