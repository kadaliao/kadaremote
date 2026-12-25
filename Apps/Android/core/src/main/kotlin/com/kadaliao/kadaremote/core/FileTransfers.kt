package com.kadaliao.kadaremote.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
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

data class Transfer(
    val id: String, val name: String, val isUpload: Boolean, val size: Long, val moved: Long = 0, val state: State = State.Waiting,
    /** Where a finished download is, or the source of an upload, as [LocalFiles] knows it. */
    val local: String? = null,
    /** Path on the computer. */
    val remote: String? = null,
) {
    sealed interface State {
        data object Waiting : State
        data object Running : State
        data object Done : State
        data class Failed(val why: String) : State
    }

    val fraction: Float get() = if (size > 0) (moved.toFloat() / size).coerceIn(0f, 1f) else if (state == State.Done) 1f else 0f
}

/** The files of this device. Calls may block. */
interface LocalFiles {
    fun open(source: String): InputStream
    /** Moves a finished download to where the user finds it, and says where that is. */
    fun keep(partial: File, name: String): String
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
        _transfers.update { all ->
            all.map { if (it.state == Transfer.State.Running || it.state == Transfer.State.Waiting) it.copy(state = Transfer.State.Failed("连接断开")) else it }
        }
        writers.values.forEach { it.close() }
        writers.clear()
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

    // MARK: Transfers

    /** Copies a local file into the computer's Downloads folder. [size] has to be exact. */
    fun upload(source: String, name: String, size: Long) = begin(Transfer(newID(), name, true, size, local = source))

    fun download(path: String, size: Long) = begin(Transfer(newID(), path.substringAfterLast('/'), false, size, remote = path))

    private fun newID() = UUID.randomUUID().toString().uppercase()

    private fun begin(t: Transfer) {
        _transfers.update { listOf(t) + it }
        start(t)
    }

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
        change(id) { it.copy(state = Transfer.State.Waiting) }
        start(t)
    }

    fun cancel(id: String) {
        senders.remove(id)?.cancel()
        link?.send(ControlMessage.FileFailed(id, "cancelled"))
        writers.remove(id)?.close()
        partial(id).delete()
        _transfers.update { all -> all.filter { it.id != id } }
    }

    fun clearFinished() = _transfers.update { all -> all.filter { it.state != Transfer.State.Done } }

    private fun find(id: String) = transfers.value.firstOrNull { it.id == id }
    private fun change(id: String, edit: (Transfer) -> Transfer) = _transfers.update { all -> all.map { if (it.id == id) edit(it) else it } }
    private fun fail(id: String, why: String?) = change(id) { it.copy(state = Transfer.State.Failed(why ?: "传输失败")) }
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
                    change(id) { it.copy(size = message.offer.size, moved = done, state = Transfer.State.Running) }
                } catch (e: IOException) { fail(id, e.message) }
            }
            is ControlMessage.FileChunk -> {
                val writer = writers[message.id] ?: return
                try {
                    withContext(Dispatchers.IO) { writer.write(attachment) }
                    change(message.id) { it.copy(moved = it.moved + attachment.size) }
                } catch (e: IOException) {
                    writers.remove(message.id)?.close()
                    link?.send(ControlMessage.FileFailed(message.id, "cancelled"))
                    fail(message.id, e.message)
                }
            }
            is ControlMessage.FileEnd -> finishDownload(message.id)
            is ControlMessage.FileDone -> change(message.id) { it.copy(state = Transfer.State.Done, moved = it.size, remote = message.path) }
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
            change(id) { it.copy(local = local, moved = it.size, state = Transfer.State.Done) }
        } catch (e: IOException) { fail(id, e.message) }
    }

    private fun send(id: String, offset: Long) {
        val link = link ?: return
        val source = find(id)?.local ?: return
        change(id) { it.copy(state = Transfer.State.Running, moved = offset) }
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
                            change(id) { it.copy(moved = it.moved + n) }
                        }
                    }
                }
                link.send(ControlMessage.FileEnd(id))
            } catch (e: CancellationException) { throw e } catch (e: Exception) { fail(id, e.message) }
        }
    }
}
