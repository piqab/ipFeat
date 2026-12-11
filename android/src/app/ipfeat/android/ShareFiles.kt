package app.ipfeat.android

import android.content.ClipData
import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.nio.file.Files

internal suspend fun shareExport(
    context: Context, directory: String, fileName: String, mime: String, title: String, write: (File) -> Unit,
) {
    val uri = withContext(Dispatchers.IO) {
        val root = File(context.cacheDir, directory).apply { mkdirs() }
        val cutoff = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
        root.listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.deleteRecursively() }
        val folder = Files.createTempDirectory(root.toPath(), "share-").toFile()
        val file = File(folder, fileName)
        write(file)
        FileProvider.getUriForFile(context, "${context.packageName}.exports", file)
    }
    val share = Intent(Intent.ACTION_SEND).setType(mime)
        .putExtra(Intent.EXTRA_STREAM, uri).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    share.clipData = ClipData.newUri(context.contentResolver, fileName, uri)
    context.startActivity(Intent.createChooser(share, title))
}
