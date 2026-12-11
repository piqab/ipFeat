package app.ipfeat.android

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.Base64
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import java.io.ByteArrayOutputStream

@Composable
internal fun RouteSharePanel(copy: Copy, settings: Settings, tag: String, onClose: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val profile = remember(tag) { runCatching { settings.exportGateway(tag) } }
    var showQR by remember { mutableStateOf(false) }
    var sharing by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val (name, json) = profile.getOrElse {
        PanelHeader(copy("Share route", "Поделиться маршрутом"), copy, back = onClose)
        Text(it.message ?: copy("Could not export the route", "Не удалось экспортировать маршрут"))
        return
    }

    PanelHeader(copy("Share route", "Поделиться маршрутом"), copy, back = if (showQR) ({ showQR = false }) else onClose)
    Text(name, style = MaterialTheme.typography.titleMedium)
    if (showQR) {
        RouteQRStream(copy, name, json)
        return
    }
    Text(copy("The exported profile includes gateway credentials.", "Экспорт содержит данные доступа к шлюзу."),
        style = MaterialTheme.typography.bodySmall)
    Button(enabled = !sharing, onClick = {
        sharing = true
        error = null
        scope.launch {
            val result = runCatching {
                val safeName = name.take(60).map { if (it.isLetterOrDigit() || it == '-') it else '_' }
                    .joinToString("").trim('_').ifEmpty { "ipfeat-route" }
                shareExport(context, "route_exports", "$safeName.json", "application/json",
                    copy("Share JSON", "Поделиться JSON")) { it.writeText(json) }
            }
            sharing = false
            error = result.exceptionOrNull()?.message
        }
    }) { Text(copy("Share JSON", "Поделиться JSON")) }
    OutlinedButton(onClick = { showQR = true }) { Text(copy("Show QR stream", "Показать QR-поток")) }
    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
}

@Composable
private fun RouteQRStream(copy: Copy, name: String, json: String) {
    var image by remember { mutableStateOf<Bitmap?>(null) }
    var index by remember { mutableStateOf(0) }
    var count by remember { mutableStateOf(0) }
    var error by remember { mutableStateOf(false) }
    LaunchedEffect(name, json) {
        val frames = withContext(Dispatchers.Default) {
            runCatching { JSONArray(Native.encodeQRS(name, json)) }.getOrNull()
        }
        if (frames == null || frames.length() == 0) {
            error = true
            return@LaunchedEffect
        }
        count = frames.length()
        while (true) {
            for (i in 0 until count) {
                val rendered = withContext(Dispatchers.Default) {
                    val png = Base64.decode(Native.renderQR(frames.getString(i)), Base64.DEFAULT)
                    BitmapFactory.decodeByteArray(png, 0, png.size)
                }
                if (rendered == null) {
                    error = true
                    return@LaunchedEffect
                }
                image = rendered
                index = i + 1
                if (count == 1) return@LaunchedEffect
                delay(350)
            }
        }
    }
    if (error) {
        Text(copy("Could not show the QR stream", "Не удалось показать QR-поток"), color = MaterialTheme.colorScheme.error)
    } else {
        Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
            Box(Modifier.weight(1f).fillMaxWidth().padding(vertical = 8.dp), contentAlignment = Alignment.Center) {
                image?.let {
                    Image(it.asImageBitmap(), copy("Route QR code", "QR-код маршрута"), Modifier.fillMaxSize(),
                        contentScale = ContentScale.Fit, filterQuality = FilterQuality.None)
                }
            }
            if (index > 0) Text(copy("Frame $index / $count", "Кадр $index / $count"))
        }
    }
}

@Composable
internal fun ImportRouteJSON(copy: Copy, settings: Settings) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var status by remember { mutableStateOf<String?>(null) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) {
            busy = true
            status = null
            scope.launch {
                val result = runCatching {
                    val json = withContext(Dispatchers.IO) {
                        val stream = checkNotNull(context.contentResolver.openInputStream(uri))
                        stream.use { input ->
                            val output = ByteArrayOutputStream()
                            val buffer = ByteArray(8192)
                            while (true) {
                                val count = input.read(buffer)
                                if (count < 0) break
                                check(output.size() + count <= 5_000_000) {
                                    copy("The JSON file is too large", "Файл JSON слишком большой")
                                }
                                output.write(buffer, 0, count)
                            }
                            output.toString(Charsets.UTF_8.name())
                        }
                    }
                    submitConfiguration { apply -> settings.importProfile("", json, apply) }?.let { throw it }
                }
                status = result.exceptionOrNull()?.message ?: copy("Gateway imported", "Шлюз импортирован")
                busy = false
            }
        }
    }
    OutlinedButton(enabled = !busy, onClick = { picker.launch(arrayOf("application/json", "text/plain")) }) {
        Text(copy("Import JSON", "Импорт JSON"))
    }
    status?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
}
