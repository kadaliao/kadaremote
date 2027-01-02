package com.kadaliao.kadaremote.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.Socket
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

data class Transfer(
    val id: String, val name: String, val isUpload: Boolean, val size: Long, val moved: Long = 0, val state: State = State.Waiting,
    /** Bytes per second over the last few seconds. */
    val rate: Double = 0.0,
    /** Where a finished download is, or the source of an upload, as [LocalFiles] knows it. */
    val local: String? = null,
    /** Path on the computer. */
    val remote: String? = null,
    /** The same for all that were on their way together. */
    val batch: Int = 0,
) {
    sealed interface State {
        data object Waiting : State
        data object Running : State
        data object Done : State
        data class Failed(val why: String) : State
    }

    val fraction: Float get() = if (size > 0) (moved.toFloat() / size).coerceIn(0f, 1f) else if (state == State.Done) 1f else 0f
    val isActive: Boolean get() = state == State.Waiting || state == State.Running
    /** Seconds to go; null while nothing moves. */
    val remaining: Double? get() = if (rate > 0) (size - moved).coerceAtLeast(0) / rate else null
}

/** Everything that is on its way, taken together. */
data class Overall(val count: Int, val fraction: Float, val rate: Double, val remaining: Double?)

val List<Transfer>.overall: Overall? get() {
    val batch = (firstOrNull { it.isActive } ?: return null).batch
    // Those of them that are done still count, or it would fall back with every one that arrives.
    val all = filter { it.isActive || it.state == Transfer.State.Done && it.batch == batch }
    val size = all.sumOf { it.size }
    val moved = all.sumOf { it.moved }
    val rate = all.sumOf { it.rate }
    return Overall(all.count { it.isActive }, if (size > 0) (moved.toFloat() / size).coerceIn(0f, 1f) else 0f, rate, if (rate > 0) (size - moved).coerceAtLeast(0) / rate else null)
}

/** The last download of a file on the computer, unless what it brought is outdated. */
fun List<Transfer>.downloadOf(path: String, size: Long): Transfer? =
    firstOrNull { !it.isUpload && it.remote == path }?.takeIf { it.state != Transfer.State.Done || it.size == size }

/** How fast something moves, judged by the last few seconds. */
internal class Pace {
    private val marks = ArrayDeque<Pair<Double, Long>>()

    /** [at] is in seconds and never goes back. */
    fun mark(moved: Long, at: Double) {
        marks.addLast(at to moved)
        // The last mark outside the span stays: it is where the span begins.
        while (marks.size > 2 && marks[1].first <= at - SPAN) marks.removeFirst()
    }

    val rate: Double get() {
        val (from, before) = marks.firstOrNull() ?: return 0.0
        val (to, now) = marks.last()
        return if (to - from >= 0.4) (now - before) / (to - from) else 0.0
    }

    private companion object { const val SPAN = 4.0 }
}

/** The files of this device. Calls may block. */
interface LocalFiles {
    fun open(source: String): InputStream
    /** Moves a finished download to where the user finds it, and says where that is. */
    fun keep(partial: File, name: String): String
    /** Whether a file that was kept is still there. */
    fun has(kept: String): Boolean = true
}

enum class RemoteSort(val title: String) {
    Recent("最近修改"), Name("名称");

    fun sorted(entries: List<DirectoryListing.Entry>): List<DirectoryListing.Entry> = when (this) {
        Recent -> entries.sortedByDescending { it.modified }
        Name -> entries.sortedWith(compareBy({ !it.isDirectory }, { it.name.lowercase() }))
    }
}

/** Browses and copies files over a connection of its own. Belongs to the thread of [scope]. */
class FileTransfers(
    private val session: RemoteSession, private val store: DeviceStore, private val identity: DeviceIdentity, private val me: PeerDescription,
    private val scope: CoroutineScope, private val files: LocalFiles, /** For downloads that are not finished. */ private val temporary: File,
) {
    private val _listing = MutableStateFlow<DirectoryListing?>(null)
    private val _loading = MutableStateFlow(false)
    private val _transfers = MutableStateFlow<List<Transfer>>(emptyList())
    private val _error = MutableStateFlow<String?>(null)
    val listing: StateFlow<DirectoryListing?> = _listing.asStateFlow()
    val loading: StateFlow<Boolean> = _loading.asStateFlow()
    val transfers: StateFlow<List<Transfer>> = _transfers.asStateFlow()
    val error: StateFlow<String?> = _error.asStateFlow()

    private var link: ControlLink? = null
    private var opening: Deferred<ControlLink>? = null
    private val writers = HashMap<String, FileOutputStream>()
    private val senders = HashMap<String, Job>()

    /** What has arrived or left so far. Shown a few times a second, not for every piece. */
    private class Count(@Volatile var moved: Long) { val pace = Pace() }
    private val counts = ConcurrentHashMap<String, Count>()
    private var ticker: Job? = null
    private val asked = HashMap<String, CompletableDeferred<ByteArray?>>()
    /** Pictures of files that were shown before, the latest last. Empty ones are of files that have none. */
    private val pictures = LinkedHashMap<String, ByteArray>(16, 0.75f, true)
    private var picturesSize = 0

    private suspend fun connection(): ControlLink {
        link?.let { return it }
        opening?.let { return it.await() }
        val task = scope.async {
            // Picking files takes the user to another app; the session may still be on its way back from that.
            if (session.endpoint == null) withTimeoutOrNull(12_000) { session.link.first { it == RemoteSession.Link.Connected || it is RemoteSession.Link.Failed } }
            val endpoint = session.endpoint ?: throw IOException("not connected")
            val key = store.device(session.deviceID)?.keyBytes ?: throw IOException("not paired")
            val socket = withContext(Dispatchers.IO) { Socket().apply { connect(endpoint, 8_000) } }
            ControlLink.connect(socket, identity, me, LinkPurpose.files, expectedKey = key) { null }
        }
        opening = task
        val new = try { task.await() } finally { opening = null }
        link = new
        scope.launch {
            try { for (item in new.messages) handle(item.message, item.attachment) } catch (e: CancellationException) { throw e } catch (_: Exception) {}
            lost(new)
        }
        return new
    }

    private fun lost(gone: ControlLink) {
        if (link !== gone) return
        link = null
        _loading.value = false
        for (t in transfers.value) if (t.isActive) fail(t.id, "连接断开")
        writers.values.forEach { it.close() }
        writers.clear()
        asked.values.forEach { it.complete(null) }
        asked.clear()
    }

    fun close() {
        senders.values.forEach { it.cancel() }
        senders.clear()
        link?.let { it.close(); lost(it) }
    }

    // MARK: Browsing

    fun list(path: String) {
        _loading.value = true
        _error.value = null
        scope.launch {
            try { connection().send(ControlMessage.ListDirectory(path)) } catch (e: CancellationException) { throw e } catch (_: Exception) {
                _loading.value = false
                _error.value = "连不上电脑的文件服务"
            }
        }
    }

    /** Whether the computer makes pictures of its files. Null while it isn't connected. */
    val canPreview: Boolean? get() = session.info.value?.let { it.previews == true }

    /** A picture of what is in a file, or null if there is none. [side] is its longest side in pixels. */
    // Whoever asks may go away any time, and must not take the connection along that is just being made.
    suspend fun preview(entry: DirectoryListing.Entry, path: String, side: Int): ByteArray? = scope.async { load(entry, path, side) }.await()

    private suspend fun load(entry: DirectoryListing.Entry, path: String, side: Int): ByteArray? {
        val key = "$side ${entry.size} ${entry.modified} $path"
        pictures[key]?.let { known -> return known.takeIf { it.isNotEmpty() } }
        if (canPreview != true) return null
        val link = try { connection() } catch (e: CancellationException) { throw e } catch (_: Exception) { return null }
        if (this.link !== link) return null
        val answer = asked.getOrPut("$side $path") { link.send(ControlMessage.RequestPreview(path, side)); CompletableDeferred() }
        val data = answer.await() ?: return null
        if (pictures.put(key, data) == null) picturesSize += data.size
        while (picturesSize > 24 shl 20) pictures.entries.iterator().let { picturesSize -= it.next().value.size; it.remove() }
        return data.takeIf { it.isNotEmpty() }
    }

    // MARK: Transfers

    /** Whether the user still has what a finished download brought. One that is gone counts as never downloaded. */
    suspend fun stillHas(t: Transfer): Boolean {
        val there = withContext(Dispatchers.IO) { t.local?.let(files::has) == true }
        if (!there) _transfers.update { all -> all.filter { it.id != t.id } }
        return there
    }

    /** Copies a local file into the computer's Downloads folder. [size] has to be exact. */
    fun upload(source: String, name: String, size: Long) = begin(Transfer(newID(), name, true, size, local = source))

    fun download(path: String, size: Long) = if (transfers.value.any { !it.isUpload && it.remote == path && it.isActive }) Unit else begin(Transfer(newID(), path.substringAfterLast('/'), false, size, remote = path))

    private fun newID() = UUID.randomUUID().toString().uppercase()

    private fun begin(t: Transfer) {
        _transfers.update { listOf(t.copy(batch = batch(it))) + it }
        start(t)
    }

    /** Which batch one that starts now belongs to. */
    private fun batch(all: List<Transfer>) = all.firstOrNull { it.isActive }?.batch ?: ((all.maxOfOrNull { it.batch } ?: 0) + 1)

    private fun start(t: Transfer) {
        scope.launch {
            try {
                val link = connection()
                link.send(if (t.isUpload) ControlMessage.UploadBegin(FileOffer(t.id, t.name, t.size)) else ControlMessage.DownloadBegin(t.id, t.remote ?: "", partial(t.id).length()))
            } catch (e: CancellationException) { throw e } catch (_: Exception) { fail(t.id, "连不上电脑的文件服务") }
        }
    }

    /** Picks up where the failed attempt stopped. */
    fun retry(id: String) {
        val t = find(id) ?: return
        val batch = batch(transfers.value)
        change(id) { it.copy(state = Transfer.State.Waiting, batch = batch) }
        start(t)
    }

    fun cancel(id: String) {
        senders.remove(id)?.cancel()
        link?.send(ControlMessage.FileFailed(id, "cancelled"))
        writers.remove(id)?.close()
        counts.remove(id)
        partial(id).delete()
        _transfers.update { all -> all.filter { it.id != id } }
    }

    fun clearFinished() = _transfers.update { all -> all.filter { it.state != Transfer.State.Done } }

    private fun find(id: String) = transfers.value.firstOrNull { it.id == id }
    private fun change(id: String, edit: (Transfer) -> Transfer) = _transfers.update { all -> all.map { if (it.id == id) edit(it) else it } }
    /** The first reason counts: after a lost connection, every writer and reader fails as well. */
    private fun fail(id: String, why: String?) {
        val count = counts.remove(id)
        change(id) { if (it.isActive) it.copy(moved = count?.moved ?: it.moved, rate = 0.0, state = Transfer.State.Failed(why ?: "传输失败")) else it }
    }

    private fun run(id: String, from: Long) {
        counts[id] = Count(from).also { it.pace.mark(from, now()) }
        change(id) { it.copy(moved = from, rate = 0.0, state = Transfer.State.Running) }
        if (ticker?.isActive == true) return
        // Also runs while nothing arrives, so that a standstill shows.
        ticker = scope.launch {
            while (counts.isNotEmpty()) {
                for ((key, count) in counts) {
                    count.pace.mark(count.moved, now())
                    change(key) { if (it.isActive) it.copy(moved = count.moved, rate = count.pace.rate) else it }
                }
                delay(250)
            }
            ticker = null
        }
    }

    private fun finish(id: String, edit: (Transfer) -> Transfer) {
        counts.remove(id)
        change(id) { edit(it.copy(moved = it.size, rate = 0.0, state = Transfer.State.Done)) }
    }

    private fun now() = System.nanoTime() / 1e9
    private fun partial(id: String) = File(temporary, "$id.kadapart")

    private suspend fun handle(message: ControlMessage, attachment: ByteArray) {
        when (message) {
            is ControlMessage.Directory -> {
                _listing.value = message.listing
                _loading.value = false
            }
            is ControlMessage.UploadReady -> send(message.id, message.offset)
            is ControlMessage.DownloadInfo -> {
                val id = message.offer.id
                if (find(id) == null) return
                try {
                    val done = partial(id).length()
                    writers[id] = FileOutputStream(partial(id), true)
                    change(id) { it.copy(size = message.offer.size) }
                    run(id, done)
                } catch (e: IOException) { fail(id, e.message) }
            }
            is ControlMessage.FileChunk -> {
                val writer = writers[message.id] ?: return
                try {
                    withContext(Dispatchers.IO) { writer.write(attachment) }
                    counts[message.id]?.let { it.moved += attachment.size }
                } catch (e: IOException) {
                    writers.remove(message.id)?.close()
                    link?.send(ControlMessage.FileFailed(message.id, "cancelled"))
                    fail(message.id, e.message)
                }
            }
            is ControlMessage.FileEnd -> finishDownload(message.id)
            is ControlMessage.FileDone -> finish(message.id) { it.copy(remote = message.path) }
            is ControlMessage.Preview -> asked.remove("${message.side} ${message.path}")?.complete(attachment)
            is ControlMessage.FileFailed -> {
                senders.remove(message.id)?.cancel()
                writers.remove(message.id)?.close()
                fail(message.id, message.message)
            }
            else -> {}
        }
    }

    private suspend fun finishDownload(id: String) {
        val writer = writers.remove(id) ?: return
        val t = find(id) ?: return
        try {
            val local = withContext(Dispatchers.IO) {
                writer.close()
                if (partial(id).length() != t.size) throw IOException("文件不完整")
                files.keep(partial(id), t.name)
            }
            finish(id) { it.copy(local = local) }
        } catch (e: IOException) { fail(id, e.message) }
    }

    private fun send(id: String, offset: Long) {
        val link = link ?: return
        val source = find(id)?.local ?: return
        run(id, offset)
        senders[id] = scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    files.open(source).use { input ->
                        var skipped = 0L
                        while (skipped < offset) {
                            val n = input.skip(offset - skipped)
                            if (n <= 0) throw IOException("文件变短了")
                            skipped += n
                        }
                        val buffer = ByteArray(256 shl 10)
                        while (true) {
                            val n = input.read(buffer)
                            if (n < 0) break
                            link.sendAndWait(ControlMessage.FileChunk(id), buffer.copyOf(n))
                            counts[id]?.let { it.moved += n }
                        }
                    }
                }
                link.send(ControlMessage.FileEnd(id))
            } catch (e: CancellationException) { throw e } catch (e: Exception) { fail(id, e.message) }
        }
    }
}
