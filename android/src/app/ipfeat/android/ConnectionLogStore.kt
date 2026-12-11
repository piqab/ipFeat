package app.ipfeat.android

import android.content.Context
import android.net.Uri
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.OutputStream
import javax.inject.Inject
import javax.inject.Singleton

@Singleton
class ConnectionLogStore @Inject constructor(@ApplicationContext private val context: Context) {
    private val current = File(context.filesDir, "connection-log.jsonl")
    private val previous = File(context.filesDir, "connection-log.previous.jsonl")
    private val revisions = MutableStateFlow(0L)
    val revision = revisions.asStateFlow()
    private val errors = MutableStateFlow(false)
    val writeFailed = errors.asStateFlow()

    @Synchronized
    fun append(payload: String) {
        try {
            val rows = JSONArray(payload)
            if (rows.length() == 0) return
            val batch = ByteArrayOutputStream()
            var size = current.length()
            for (index in 0 until rows.length()) {
                val line = (rows.getJSONObject(index).toString() + "\n").toByteArray(Charsets.UTF_8)
                if (size + line.size > MAX_FILE_BYTES) {
                    appendBatch(batch)
                    if (previous.exists()) check(previous.delete())
                    if (current.exists()) check(current.renameTo(previous))
                    size = 0
                }
                batch.write(line)
                size += line.size
            }
            appendBatch(batch)
            revisions.value++
            errors.value = false
        } catch (failure: Exception) {
            errors.value = true
        }
    }

    private fun appendBatch(batch: ByteArrayOutputStream) {
        if (batch.size() == 0) return
        current.appendBytes(batch.toByteArray())
        batch.reset()
    }

    @Synchronized
    fun read(): List<JSONObject> = entries().asReversed()

    private fun entries(): List<JSONObject> = buildList {
        for (file in listOf(previous, current)) {
            if (!file.isFile) continue
            file.useLines { lines ->
                lines.forEach { line ->
                    val entry = runCatching { JSONObject(line) }.getOrNull() ?: return@forEach
                    // Remove request details written by older versions while retaining the connection history.
                    when (entry.optString("status")) {
                        "http_request", "https_request" -> return@forEach
                    }
                    entry.remove("http_method")
                    entry.remove("http_path")
                    add(entry)
                }
            }
        }
    }

    fun export(uri: Uri) {
        writeExport(checkNotNull(context.contentResolver.openOutputStream(uri, "wt")))
    }

    fun writeExport(output: OutputStream) {
        output.bufferedWriter(Charsets.UTF_8).use { writer ->
            val snapshot = synchronized(this) { entries() }
            snapshot.forEach {
                writer.write(it.toString())
                writer.newLine()
            }
        }
    }

    companion object {
        private const val MAX_FILE_BYTES = 1024 * 1024L
    }
}
