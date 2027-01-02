package com.kadaliao.kadaremote.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.util.Random

private fun payload(size: Int, seed: Int) = ByteArray(size).also { Random(seed.toLong()).nextBytes(it) }

class FramesTest {
    @Test fun roundTripsWithoutLoss() {
        for (size in listOf(1, 900, 1200, 40_000, 400_000)) {
            val data = payload(size, 7)
            val frame = PacketizedFrame(5, data, AssembledFrame.KEY)
            val a = FrameAssembler()
            val out = frame.packets.shuffled().flatMap { a.insert(it, 1) }
            assertEquals(1, out.size)
            assertArrayEquals(data, out[0].data)
            assertEquals(9, out[0].captureTime)
            assertTrue(frame.packets.all { it.size + DatagramCipher.OVERHEAD <= Wire.MAX_DATAGRAM })
        }
    }

    @Test fun redundancyRepairsLossWithoutAsking() {
        val random = Random(1)
        repeat(60) { trial ->
            val data = payload(1 + random.nextInt(200_000), trial)
            val frame = PacketizedFrame(1, data, AssembledFrame.KEY, 0.25)
            // Drop as many shards of each block as it has parity.
            val dropped = HashMap<Int, Int>()
            val a = FrameAssembler()
            val out = ArrayList<AssembledFrame>()
            for (p in frame.packets.shuffled(random)) {
                val h = ShardHeader.read(ByteReader(p))
                val gone = dropped[h.block] ?: 0
                if (gone < h.parityCount) dropped[h.block] = gone + 1 else out += a.insert(p, 1)
            }
            assertArrayEquals("trial $trial", data, out.firstOrNull()?.data)
        }
    }

    @Test fun nackBringsBackMissingShards() {
        val frames = (1..3).map { PacketizedFrame(it, payload(30_000, it), if (it == 1) AssembledFrame.KEY else 0) }
        val a = FrameAssembler()
        val out = ArrayList<AssembledFrame>()
        frames[0].packets.forEach { out += a.insert(it, 0) }
        // Frame 2 loses two shards, frame 3 is lost entirely but announced.
        frames[1].packets.forEachIndexed { i, p -> if (i != 3 && i != 11) out += a.insert(p, 1000) }
        a.noteTail(3, 1000)
        assertEquals(listOf(1), out.map { it.id })
        val nacks = a.poll(30_000, 10_000).nacks
        assertEquals(listOf(3, 11), nacks.filter { it.frame == 2 }.map { it.index }.sorted())
        assertTrue(Nack(3, 255, 255) in nacks)
        // Not asked again within a round trip.
        assertTrue(a.poll(31_000, 10_000).nacks.isEmpty())
        for (n in nacks) frames[n.frame - 1].packets(n).forEach { out += a.insert(it, 40_000) }
        assertEquals(listOf(1, 2, 3), out.map { it.id })
        out.forEach { assertArrayEquals(payload(30_000, it.id), it.data) }
    }

    @Test fun recoveryFrameSkipsAGap() {
        val a = FrameAssembler()
        fun deliver(id: Int, flags: Int, now: Long) = PacketizedFrame(id, payload(100, 1), flags).packets.flatMap { a.insert(it, now) }.map { it.id }
        assertEquals(emptyList<Int>(), deliver(10, 0, 0))
        assertEquals(RecoveryNeed.Keyframe, a.poll(1, 1000).need)
        assertEquals(listOf(11), deliver(11, AssembledFrame.KEY, 1000))
        assertEquals(emptyList<Int>(), deliver(13, 0, 2000))
        assertEquals(RecoveryNeed.None, a.poll(3000, 1000).need)
        assertEquals(RecoveryNeed.Reference, a.poll(200_000, 1000).need)
        assertEquals(listOf(14), deliver(14, AssembledFrame.RECOVERY, 210_000))
        assertEquals(listOf(15), deliver(15, 0, 220_000))
        assertEquals(RecoveryNeed.None, a.poll(230_000, 1000).need)
    }

    /** Frame numbers are unsigned on the wire. */
    @Test fun countsPastTheSignBit() {
        val a = FrameAssembler()
        val ids = (0..3).map { Int.MAX_VALUE - 1 + it }
        val out = ids.flatMapIndexed { i, id -> PacketizedFrame(id, payload(50, i), if (i == 0) AssembledFrame.KEY else 0).packets.flatMap { a.insert(it, 1) } }
        assertEquals(ids, out.map { it.id })
    }

    @Test fun garbageIsIgnored() {
        val a = FrameAssembler()
        for (n in 0 until 400) a.insert(payload(n * 3, n), 0)
    }

    @Test fun meterSeesLossAndDelay() {
        val m = ReceiveMeter()
        val p = PacketizedFrame(1, ByteArray(100), 0).packets[0]
        m.report(0)
        for (i in 1..100) if (i % 10 != 0) { m.received(i.toLong(), 1000); m.video(PacketizedFrame.stamp(p, i * 1000), i * 1000L + 5000) }
        var r = m.report(100_000)
        assertTrue(r.lossPermille in 80..120 && r.queueDelay == 0)
        for (i in 101..200) { m.received(i.toLong(), 1000); m.video(PacketizedFrame.stamp(p, i * 1000), i * 1000L + 45_000) }
        r = m.report(200_000)
        // Eleven lost out of 200 over both windows.
        assertEquals(50, r.lossPermille)
        assertEquals(40, r.queueDelay)
    }
}

class InputTest {
    private fun count(packet: ByteArray) = packet[4].toInt()
    private fun first(packet: ByteArray) = ByteReader(packet).u32()

    @Test fun repeatsUntilAcknowledged() {
        val tx = InputSender()
        tx.push(InputEvent.Key(4, true))
        assertEquals(1, count(tx.packet(1000, 20_000)!!))
        assertNull(tx.packet(2000, 20_000))
        tx.push(InputEvent.Key(4, false))
        val both = tx.packet(3000, 20_000)!!
        assertEquals(1, first(both))
        assertEquals(2, count(both))
        tx.acknowledge(1)
        val again = tx.packet(30_000, 20_000)!!
        assertEquals(2, first(again))
        assertEquals(1, count(again))
        tx.acknowledge(2)
        assertTrue(tx.isIdle)
        assertNull(tx.packet(90_000, 20_000))
    }

    @Test fun unsentMovesCollapse() {
        val tx = InputSender()
        for (i in 0 until 10) tx.push(InputEvent.Move(UnitPoint(i / 10.0, 0.0)))
        assertEquals(1, count(tx.packet(1, 1)!!))
    }

    @Test fun longTextKeepsCharactersWhole() {
        val text = "远程👨‍👩‍👧桌面".repeat(60)
        val parts = InputEvent.text(text).map { (it as InputEvent.Text).text }
        assertTrue(parts.size > 1)
        assertEquals(text, parts.joinToString(""))
        assertTrue(parts.all { it.encodeToByteArray().size <= 240 && !it.first().isLowSurrogate() && it.first() != '\u200d' && it.last() != '\u200d' })
    }

    @Test fun strokesOfAUSKeyboard() {
        assertEquals(0x04, Keys.stroke('a')!!.usage)
        assertTrue(Keys.stroke('A')!!.shift)
        assertEquals(0x1F, Keys.stroke('@')!!.usage)
        assertEquals(0x27, Keys.stroke(')')!!.usage)
        assertEquals(Keys.stroke('/')!!.usage, Keys.stroke('?')!!.usage)
        assertNull(Keys.stroke('é'))
        assertEquals(0x45, Keys.function(12))
    }
}

class CryptoTest {
    @Test fun datagramsRejectReplayAndTampering() {
        val a = randomBytes(32)
        val b = randomBytes(32)
        val tx = DatagramCipher(9, a, b)
        val rx = DatagramCipher(9, b, a)
        val packets = (0 until 3000).map { tx.seal(DatagramType.Video, byteArrayOf(it.toByte())) }
        assertArrayEquals(byteArrayOf(10), rx.open(packets[10])!!.payload)
        assertNull(rx.open(packets[10]))
        assertArrayEquals(byteArrayOf(5), rx.open(packets[5])!!.payload)
        assertEquals(3000L, rx.open(packets[2999])!!.number)
        assertNull(rx.open(packets[6]))  // Older than the window.
        assertArrayEquals(byteArrayOf(2500.toByte()), rx.open(packets[2500])!!.payload)
        val bad = packets[2600].copyOf().also { it[it.size - 1] = (it[it.size - 1].toInt() xor 1).toByte() }
        assertNull(rx.open(bad))
        assertNotNull(rx.open(packets[2600]))
        assertNull(DatagramCipher(8, b, a).open(packets[0]))
    }

    @Test fun acceptsEveryPacketOnceInAnyOrder() {
        val key = randomBytes(32)
        val tx = DatagramCipher(1, key, key)
        val rx = DatagramCipher(1, key, key)
        val packets = (0 until 9000).map { tx.seal(DatagramType.Audio, byteArrayOf()) }
        for (part in packets.chunked(700)) assertTrue(part.shuffled(Random(3)).all { rx.open(it) != null })
        assertTrue(packets.all { rx.open(it) == null })
    }

    /** RFC 8032 and RFC 7748 have the numbers for these. */
    @Test fun matchesPublishedVectors() {
        fun hex(s: String) = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val identity = DeviceIdentity(hex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"))
        assertArrayEquals(hex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"), identity.publicKey)
        assertTrue(Crypto.verify(identity.publicKey, identity.sign(byteArrayOf(1, 2)), byteArrayOf(1, 2)))
        assertFalse(Crypto.verify(identity.publicKey, identity.sign(byteArrayOf(1, 2)), byteArrayOf(1, 3)))
        // RFC 5869, test case 1.
        assertArrayEquals(hex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf"),
            Crypto.hkdf(ByteArray(22) { 0x0b }, hex("000102030405060708090a0b0c"), hex("f0f1f2f3f4f5f6f7f8f9")))
    }

    @Test fun pairing() {
        assertEquals("K7PM2QXR", PairingCode.normalize(" k7pm-2qxr "))
        assertEquals(16, DeviceIdentity.fingerprint(DeviceIdentity(randomBytes(32)).publicKey).length)
        val link = PairingLink.parse("kadaremote://pair?n=%E4%B9%A6%E6%88%BF%20Mac&a=100.101.1.2,mac.tail.ts.net&p=47820&f=ABCD&c=K7PM2QXR")
        assertEquals(PairingLink("书房 Mac", listOf("100.101.1.2", "mac.tail.ts.net"), 47820, "ABCD", "K7PM2QXR"), link)
        assertNull(PairingLink.parse("https://example.com"))
        assertNull(PairingLink.parse("书房"))
    }

    @Test fun recognisesTailnetAddresses() {
        fun tailnet(s: String) = InetAddress.getByName(s).isTailnet
        assertTrue(tailnet("100.100.1.1") && tailnet("::ffff:100.64.0.9") && tailnet("fd7a:115c:a1e0::9"))
        assertFalse(tailnet("100.1.1.1") || tailnet("192.168.1.2"))
    }
}

class MessagesTest {
    @Test fun unknownMessagesAreSkipped() {
        val json = """{"somethingNew":{"_0":1}}""".encodeToByteArray()
        val frame = ByteWriter().run { u32(json.size); bytes(json); toByteArray() }
        assertNull(ControlCodec.decode(frame))
        val (message, attachment) = ControlCodec.decode(ControlCodec.encode(ControlMessage.Ping(7), byteArrayOf(1, 2)))!!
        assertEquals(ControlMessage.Ping(7), message)
        assertArrayEquals(byteArrayOf(1, 2), attachment)
    }
}

class TransfersTest {
    @Test fun paceFollowsTheLastSeconds() {
        val p = Pace()
        p.mark(0, 100.0)
        p.mark(500_000, 100.1)
        // One instant says nothing about speed.
        assertEquals(0.0, p.rate, 0.0)
        for (i in 1..40) p.mark(i * 250_000L, 100 + i * 0.25)
        assertEquals(1_000_000.0, p.rate, 1000.0)
        // Nothing arrives any more.
        for (i in 1..20) p.mark(10_000_000, 110 + i * 0.25)
        assertEquals(0.0, p.rate, 0.0)
    }

    @Test fun togetherTheyNeverFallBack() {
        fun down(id: String, size: Long, moved: Long, state: Transfer.State, batch: Int) = Transfer(id, id, false, size, moved, state, remote = "/$id", batch = batch)
        val early = down("a", 1000, 1000, Transfer.State.Done, 1)
        val all = listOf(down("c", 100, 50, Transfer.State.Running, 2), down("b", 300, 300, Transfer.State.Done, 2), early)
        assertEquals(1, all.overall!!.count)
        assertEquals(350f / 400, all.overall!!.fraction, 0.001f)
        assertNull(listOf(early).overall)
        assertEquals(early, all.downloadOf("/a", 1000))
        assertNull(all.downloadOf("/a", 999))
    }
}

class HevcTest {
    private fun hex(s: String) = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private val sps = hex("420101016000000300b00000030000030078a003c0801107cb8817b916452ffcb9fc4feb016a04040401")

    /** From VideoToolbox, which the host uses, and from x265. Coded sizes are larger: the rest is cut off. */
    @Test fun readsThePictureSize() {
        assertEquals(1920 to 1080, AccessUnit.pictureSize(sps))
        assertEquals(1170 to 2532, AccessUnit.pictureSize(hex("420101016000000300b00000030000030096a002508009f1c44f8817b916452ffcb9fc4feb016a04040401")))
        assertEquals(852 to 394, AccessUnit.pictureSize(hex("420101016000000300b0000003000003005aa006c20191cf26205ee45914bff2e7f13fac05a810101004")))
        assertEquals(1920 to 1080, AccessUnit.pictureSize(hex("420101016000000300900000030000030078a003c08010e596566924caf0168080000003008000000f04")))
        assertEquals(852 to 394, AccessUnit.pictureSize(hex("42010101600000030090000003000003005aa006b20191dc996566924caf016808000003000800000300f040")))
    }

    @Test fun turnsLengthsIntoStartCodes() {
        val unit = byteArrayOf(0x26, 1, 9, 9)
        val frame = ByteWriter().run {
            u8(1); u16(sps.size); bytes(sps)
            bytes(byteArrayOf(0, 0, 0, 4)); bytes(unit)
            toByteArray()
        }
        val out = AccessUnit.of(frame)!!
        assertEquals(1920 to 1080, out.width to out.height)
        assertEquals(sps.size + 4, out.header)
        assertArrayEquals(byteArrayOf(0, 0, 0, 1) + sps + byteArrayOf(0, 0, 0, 1) + unit, out.data)
        assertEquals(0, AccessUnit.of(byteArrayOf(0, 0, 0, 0, 4) + unit)!!.header)
        assertNull(AccessUnit.of(byteArrayOf(0, 0, 0, 1, 4) + unit))
        assertNull(AccessUnit.of(byteArrayOf()))
    }
}
