package com.kadaliao.kadaremote.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.FixMethodOrder
import org.junit.Test
import org.junit.runners.MethodSorters
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors

/** Talks to a real computer, see scripts/android-host-test.sh. Skipped when there is none. */
@FixMethodOrder(MethodSorters.NAME_ASCENDING)  // The first one pairs: a code works only once.
class HostTest {
    private val address = System.getenv("KADA_ADDRESS").orEmpty()
    private val code = System.getenv("KADA_CODE").orEmpty()
    private val folder = File.createTempFile("kada", "").apply { delete(); mkdirs() }
    private val executor = Executors.newSingleThreadExecutor { Thread(it, "main") }
    private val main = executor.asCoroutineDispatcher()
    private val scope = CoroutineScope(SupervisorJob() + main)
    private val me = PeerDescription("单元测试", "JVM")
    private val store = DeviceStore(folder)

    @Before fun needsHost() = assumeTrue("no host given", address.isNotEmpty())

    @After fun cleanUp() {
        scope.cancel()
        main.close()
        folder.deleteRecursively()
    }

    private class Recorder : VideoOutput {
        val stream = ByteArrayOutputStream()
        @Volatile var frames = 0
        private var listener: VideoOutput.Listener? = null
        private var size = 0 to 0

        override fun begin(listener: VideoOutput.Listener) { this.listener = listener }
        override fun decode(frame: AssembledFrame): Boolean {
            val unit = AccessUnit.of(frame.data) ?: return false
            if (frame.isKey) size = unit.width to unit.height
            synchronized(stream) { stream.write(unit.data) }
            frames++
            listener?.decoded(frame, size.first, size.second)
            return true
        }
        override fun end() { listener = null }
    }

    private class Speaker : AudioOutput {
        @Volatile var packets = 0
        override fun start() {}
        override fun stop() {}
        override fun setMuted(muted: Boolean) {}
        override fun play(packet: ByteArray) { packets++ }
    }

    private fun onMain(body: suspend CoroutineScope.() -> Unit) = runBlocking { withTimeout(20_000) { withContext(main, body) } }

    private fun session(video: VideoOutput = Recorder(), audio: AudioOutput = Speaker(), code: String? = this.code.takeIf { store.devices.value.isEmpty() }): RemoteSession {
        val device = store.add(parseAddress(address)!!)
        return RemoteSession(device, store, identity, me, scope, video, audio, code)
    }

    private suspend fun RemoteSession.pair() {
        open()
        val end = link.first { it is RemoteSession.Link.Connected || it is RemoteSession.Link.Failed || it is RemoteSession.Link.NeedsCode }
        assertEquals(RemoteSession.Link.Connected, end)
    }

    @Test fun asksForACodeOnlyOnce() = onMain {
        val s = session(code = null)
        s.open()
        assertEquals(RemoteSession.Link.NeedsCode(null), s.link.first { it is RemoteSession.Link.NeedsCode })
        s.submit("AAAA AAAA")
        val again = s.link.first { it is RemoteSession.Link.NeedsCode } as RemoteSession.Link.NeedsCode
        assertTrue("${again.attemptsLeft}", again.attemptsLeft in 1..4)
        s.submit(code.chunked(4).joinToString(" ").lowercase())
        s.link.first { it == RemoteSession.Link.Connected }
        val info = s.info.first { it != null }!!
        assertTrue(info.os.isNotEmpty())
        s.close()
        // Known by its key from now on.
        val saved = store.devices.value.single()
        assertTrue(saved.key != null && saved.os == info.os)
        session().apply { pair(); close() }
        // Somebody else at that address is refused.
        store.update(saved.id) { it.copy(key = java.util.Base64.getEncoder().encodeToString(DeviceIdentity(randomBytes(32)).publicKey)) }
        val fooled = session().apply { open() }
        assertTrue((fooled.link.first { it is RemoteSession.Link.Failed } as RemoteSession.Link.Failed).why.contains("身份"))
    }

    @Test fun showsTheDesktop() = onMain {
        val video = Recorder()
        val s = session(video)
        s.pair()
        s.enterDesktop()
        s.stream.first { it == RemoteSession.Stream.Live }
        assertTrue(s.videoSize.value.width >= 640 && s.displays.value.isNotEmpty())
        s.send(InputEvent.Move(UnitPoint(0.25, 0.75)))
        s.type("远程 hello")
        s.chord(listOf(Keys.LEFT_COMMAND), Keys.stroke('c')!!.usage)
        delay(3_000)
        val stats = s.stats.first { it.width > 0 }
        println("host test: $stats, ${video.frames} frames, cursor ${s.cursor?.shape}, route ${s.route.value}")
        assertTrue("latency ${stats.latency}", stats.latency in 0..1500)
        // Nobody watches: the host falls silent within seconds, and comes back with a whole picture.
        s.pause()
        delay(200)
        val before = video.frames
        delay(1_000)
        assertEquals(before, video.frames)
        s.resume()
        withTimeout(6_000) { while (video.frames == before) delay(20) }
        s.leaveDesktop()
        assertEquals(RemoteSession.Stream.Off, s.stream.value)
        // Beside the others, so that nothing on this computer has to move.
        s.enterDesktop(selection = DisplaySelection.Virtual(1248, 660, extends = true))
        s.stream.first { it == RemoteSession.Stream.Live }
        println("host test: virtual ${s.videoSize.value} on ${s.displays.value.firstOrNull { it.id == s.currentDisplay.value }}")
        s.close()
        System.getenv("KADA_OUT")?.takeIf(String::isNotEmpty)?.let { File(it, "desktop.hevc").writeBytes(video.stream.toByteArray()) }
    }

    @Test fun copiesFilesBothWays() = onMain {
        val s = session()
        s.pair()
        val data = ByteArray(5_300_000).also { java.util.Random(4).nextBytes(it) }
        val source = File(folder, "source").apply { writeBytes(data) }
        val kept = File(folder, "kept")
        val local = object : LocalFiles {
            override fun open(source: String) = File(source).inputStream()
            override fun keep(partial: File, name: String): String { partial.renameTo(kept); return name }
        }
        val files = FileTransfers(s, store, identity, me, scope, local, folder)
        files.list("~/Downloads")
        val listing = files.listing.first { it != null }!!
        assertEquals(null, listing.error)
        files.upload(source.path, "kada-android-test.bin", source.length())
        suspend fun finished(): Transfer = files.transfers.first { all -> all.first().state.let { it is Transfer.State.Done || it is Transfer.State.Failed } }.first()
        val up = finished()
        assertEquals(Transfer.State.Done, up.state)
        val onHost = File(up.remote.orEmpty())
        try {
            assertArrayEquals(data, onHost.readBytes())
            files.download(onHost.path, data.size.toLong())
            files.download(onHost.path, data.size.toLong())
            assertEquals(2, files.transfers.value.size)
            val down = finished()
            assertEquals(down, files.transfers.value.downloadOf(onHost.path, data.size.toLong()))
            assertEquals(null, files.transfers.value.downloadOf(onHost.path, 1))
            assertEquals(null, files.transfers.value.overall)
            assertEquals(0.0, down.rate, 0.0)
            assertTrue(!down.isUpload)
            assertEquals(Transfer.State.Done, down.state)
            assertArrayEquals(data, kept.readBytes())
        } finally { onHost.delete() }
        // Every Mac has these.
        files.list("/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources")
        val icons = files.listing.first { it?.path?.endsWith("Resources") == true }!!
        val icon = icons.entries.first { it.name.endsWith(".icns") && it.size > 50_000 }
        val picture = files.preview(icon, icons.path + "/" + icon.name, 160)
        assertTrue("a picture of ${icon.name}", picture != null && picture[0] == 0xFF.toByte() && picture[1] == 0xD8.toByte())
        assertEquals(null, files.preview(icon, "/nowhere/at-all", 160))
        files.download("/nowhere/at-all", 10)
        assertTrue(finished().state is Transfer.State.Failed)
        files.close()
        s.close()
    }

    @Test fun opensATerminalAndFindsItAgain() = onMain {
        session().apply { pair(); close() }
        val device = store.devices.value.single().id
        val t = RemoteTerminal(device, store, identity, me, scope)
        val text = StringBuilder()
        t.onOutput = { data, _ -> text.append(data.decodeToString()) }
        t.onReset = { fail("nothing to reset") }
        suspend fun until(what: String) = withTimeout(10_000) { while (what !in text) delay(20) }
        t.start(80, 24)
        t.state.first { it is RemoteTerminal.State.Locked }
        t.unlock("wrong")
        assertTrue((t.state.first { it is RemoteTerminal.State.Locked } as RemoteTerminal.State.Locked).why != null)
        t.unlock("dry-run")
        t.state.first { it == RemoteTerminal.State.Open }
        t.resize(100, 30)
        t.send("stty size; echo kada-\$((40+2))\r".encodeToByteArray())
        until("30 100")
        until("kada-42")
        // More than the host sends without hearing that it was shown.
        t.send("seq 1 60000; echo end-\$((1+1))\r".encodeToByteArray())
        until("60000")
        until("end-2")
        // The connection goes away and the shell stays.
        val length = text.length
        t.close()
        t.start(100, 30)
        t.state.first { it == RemoteTerminal.State.Open }
        t.send("echo again-\$((3+4))\r".encodeToByteArray())
        until("again-7")
        assertTrue("shown twice", text.length - length < 2_000)
        t.end()
        assertNotEquals("", (t.state.first { it is RemoteTerminal.State.Ended } as RemoteTerminal.State.Ended).why)
    }

    private companion object { val identity = DeviceIdentity(randomBytes(32)) }
}
