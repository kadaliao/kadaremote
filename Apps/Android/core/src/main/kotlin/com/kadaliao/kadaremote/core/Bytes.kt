package com.kadaliao.kadaremote.core

/** Little-endian binary writer for media packets. */
class ByteWriter(capacity: Int = 64) {
    private var buffer = ByteArray(capacity)
    var size = 0
        private set

    private fun room(n: Int) {
        if (size + n > buffer.size) buffer = buffer.copyOf(maxOf(buffer.size * 2, size + n))
    }

    fun u8(v: Int) { room(1); buffer[size++] = v.toByte() }
    fun u16(v: Int) { u8(v); u8(v ushr 8) }
    fun u32(v: Int) { u16(v); u16(v ushr 16) }
    fun u64(v: Long) { u32(v.toInt()); u32((v ushr 32).toInt()) }
    fun bytes(v: ByteArray, from: Int = 0, count: Int = v.size - from) {
        room(count)
        v.copyInto(buffer, size, from, from + count)
        size += count
    }

    fun toByteArray(): ByteArray = buffer.copyOf(size)
}

class ShortPacket : Exception()

/** Little-endian reader; throws a [ShortPacket] of its own, since input is remote. */
class ByteReader(private val data: ByteArray, private var offset: Int = 0, private val end: Int = data.size) {
    val remaining: Int get() = end - offset

    fun u8(): Int {
        if (remaining < 1) throw ShortPacket()
        return data[offset++].toInt() and 0xff
    }

    fun u16(): Int = u8() or (u8() shl 8)
    fun i16(): Int = u16().toShort().toInt()
    /** An unsigned 32-bit number in a signed one; compare such numbers with [seqDiff]. */
    fun u32(): Int = u16() or (u16() shl 16)
    fun u64(): Long = (u32().toLong() and 0xffffffffL) or (u32().toLong() shl 32)

    fun bytes(count: Int): ByteArray {
        if (count < 0 || remaining < count) throw ShortPacket()
        offset += count
        return data.copyOfRange(offset - count, offset)
    }

    fun rest(): ByteArray = bytes(remaining)
}

object MonoClock {
    fun micros(): Long = System.nanoTime() / 1000
}

/** Signed distance `a - b` on a wrapping 32-bit counter. */
fun seqDiff(a: Int, b: Int): Int = a - b
