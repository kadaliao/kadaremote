package com.kadaliao.kadaremote

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.core.net.toUri
import com.kadaliao.kadaremote.core.LocalFiles
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.UUID

/** Files of this device by their `content:` addresses. Calls may block. */
class PhoneFiles(private val context: Context) : LocalFiles {
    override fun open(source: String): InputStream = context.contentResolver.openInputStream(source.toUri()) ?: throw IOException("文件打不开")

    /** Puts a download into the KadaRemote folder in Downloads. */
    override fun keep(partial: File, name: String): String {
        val type = type(name)
        val files = context.contentResolver
        val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.MIME_TYPE, type)
            put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/KadaRemote")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val target = files.insert(collection, values) ?: throw IOException("手机的“下载”文件夹写不进去")
        try {
            (files.openOutputStream(target) ?: throw IOException("手机的“下载”文件夹写不进去")).use { out -> partial.inputStream().use { it.copyTo(out, 1 shl 20) } }
            files.update(target, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
        } catch (e: Exception) {
            files.delete(target, null, null)
            throw if (e is IOException) e else IOException(e.message)
        }
        partial.delete()
        return target.toString()
    }

    override fun has(kept: String) = try { context.contentResolver.openFileDescriptor(kept.toUri(), "r")?.use { true } == true } catch (_: IOException) { false } catch (_: SecurityException) { false }

    class Picked(val source: Uri, val name: String, val size: Long)

    companion object {
        fun type(name: String) = MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase()) ?: "application/octet-stream"

        /** Name and exact size of what the user picked. The computer has to know the size beforehand, so a source that can't tell is copied first. */
        fun look(context: Context, uri: Uri): Picked? {
            val files = context.contentResolver
            val name = try {
                files.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
            } catch (_: Exception) { null } ?: uri.lastPathSegment?.substringAfterLast('/') ?: "文件"
            try {
                val size = files.openAssetFileDescriptor(uri, "r")?.use { it.length } ?: return null
                if (size >= 0) return Picked(uri, name, size)
                val copy = File(context.cacheDir, "uploads").apply { mkdirs() }.resolve(UUID.randomUUID().toString())
                files.openInputStream(uri)?.use { from -> copy.outputStream().use { from.copyTo(it, 1 shl 20) } } ?: return null
                return Picked(Uri.fromFile(copy), name, copy.length())
            } catch (_: IOException) { return null } catch (_: SecurityException) { return null }
        }

        /** What is left of transfers from earlier launches. */
        fun tidy(context: Context) {
            for (folder in listOf("downloads", "uploads")) File(context.cacheDir, folder).listFiles()?.forEach { it.delete() }
        }
    }
}
