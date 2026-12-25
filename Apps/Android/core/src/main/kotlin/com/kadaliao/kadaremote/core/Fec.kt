package com.kadaliao.kadaremote.core

/**
 * Systematic Reed–Solomon erasure code over GF(2^8) with a Cauchy matrix, the same as
 * `CKadaFEC`. k data shards + m parity shards, k <= 128, m <= 64, all `len` bytes long;
 * any k of the k+m shards rebuild the data.
 */
internal object Fec {
    private const val MAX_M = 64
    private val exp = IntArray(512)
    private val log = IntArray(256)

    init {
        var x = 1
        for (i in 0 until 255) {
            exp[i] = x
            log[x] = i
            x = x shl 1
            if (x and 0x100 != 0) x = x xor 0x11d
        }
        for (i in 255 until 512) exp[i] = exp[i - 255]
    }

    private fun mul(a: Int, b: Int) = if (a != 0 && b != 0) exp[log[a] + log[b]] else 0
    private fun inverse(a: Int) = exp[255 - log[a]]
    /** Row i, column j. x = 255 - i and y = j never collide: i < 64, j < 128. */
    private fun coefficient(i: Int, j: Int) = inverse((255 - i) xor j)

    /** dst ^= c * src */
    private fun mulAdd(dst: ByteArray, dstAt: Int, src: ByteArray, srcAt: Int, c: Int, len: Int) {
        if (c == 0) return
        val table = ByteArray(256) { mul(c, it).toByte() }
        for (i in 0 until len) dst[dstAt + i] = (dst[dstAt + i].toInt() xor table[src[srcAt + i].toInt() and 0xff].toInt()).toByte()
    }

    /** Parity of the [k] shards that start at [at]. Only tests need it here. */
    fun encode(data: ByteArray, at: Int, k: Int, m: Int, len: Int): ByteArray {
        val parity = ByteArray(m * len)
        for (i in 0 until m) for (j in 0 until k) mulAdd(parity, i * len, data, at + j * len, coefficient(i, j), len)
        return parity
    }

    /**
     * [data] holds k shards from [at] on, [parity] m shards; `have[i]` says whether shard i
     * (data first, then parity) arrived. Missing data shards are rebuilt in place, with
     * [parity] as scratch. False when too few shards arrived.
     */
    fun decode(data: ByteArray, at: Int, k: Int, parity: ByteArray, m: Int, len: Int, have: BooleanArray): Boolean {
        val missing = (0 until k).filter { !have[it] }
        val e = missing.size
        if (e == 0) return true
        if (e > MAX_M) return false
        val rows = (0 until m).filter { have[k + it] }.take(e)
        if (rows.size < e) return false

        // Parity minus the known data leaves e equations in the e missing shards.
        val a = Array(e) { x ->
            for (j in 0 until k) if (have[j]) mulAdd(parity, rows[x] * len, data, at + j * len, coefficient(rows[x], j), len)
            IntArray(2 * e).also { row ->
                for (y in 0 until e) row[y] = coefficient(rows[x], missing[y])
                row[e + x] = 1
            }
        }
        // Invert by Gauss–Jordan. Cauchy submatrices are never singular.
        for (c in 0 until e) {
            val pivot = (c until e).firstOrNull { a[it][c] != 0 } ?: return false
            if (pivot != c) { val t = a[c]; a[c] = a[pivot]; a[pivot] = t }
            val scale = inverse(a[c][c])
            for (y in 0 until 2 * e) a[c][y] = mul(a[c][y], scale)
            for (x in 0 until e) {
                val f = a[x][c]
                if (x == c || f == 0) continue
                for (y in 0 until 2 * e) a[x][y] = a[x][y] xor mul(f, a[c][y])
            }
        }
        for (y in 0 until e) {
            val out = at + missing[y] * len
            data.fill(0, out, out + len)
            for (x in 0 until e) mulAdd(data, out, parity, rows[x] * len, a[y][e + x], len)
        }
        return true
    }
}
