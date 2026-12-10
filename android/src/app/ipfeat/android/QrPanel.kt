@file:Suppress("DEPRECATION")

package app.ipfeat.android

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.hardware.Camera
import android.os.SystemClock
import android.view.SurfaceHolder
import android.view.SurfaceView
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

@Composable
internal fun QrPanel(copy: Copy, settings: Settings, onClose: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var allowed by remember { mutableStateOf(context.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) }
    var profile by remember { mutableStateOf<Pair<String, String>?>(null) }
    var progress by remember { mutableStateOf<Pair<Int, Int>?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed = it }
    LaunchedEffect(Unit) { if (!allowed) permission.launch(Manifest.permission.CAMERA) }
    PanelHeader(copy("Scan QR", "Сканировать QR"), copy, back = if (busy) null else onClose)
    val imported = profile
    when {
        imported != null -> {
            Text(imported.first, style = MaterialTheme.typography.titleMedium)
            Button(onClick = {
                busy = true
                error = null
                scope.launch {
                    val failure = submitConfiguration { apply -> settings.importProfile(imported.first, imported.second, apply) }
                    busy = false
                    if (failure == null) onClose() else error = failure.message ?: copy("Could not import", "Не удалось импортировать")
                }
            }, enabled = !busy) {
                Text(if (busy) copy("Importing…", "Импорт…") else copy("Add route", "Добавить маршрут"))
            }
        }
        allowed -> {
            val (received, total) = progress ?: (0 to 0)
            Text(if (total == 0) copy("Point the camera at the QR stream", "Наведите камеру на QR-поток")
                else copy("Frames $received / $total", "Кадры $received / $total"))
            CameraPreview(
                onFrame = { frame ->
                    if (frame.has("error")) {
                        error = copy("Continue scanning the same QR stream", "Продолжайте сканировать тот же QR-поток")
                    } else {
                        error = null
                        progress = frame.optInt("received") to frame.optInt("total")
                        if (frame.has("configuration")) profile = frame.getString("name") to frame.getString("configuration")
                    }
                },
                onCameraError = { error = copy("Could not open the camera", "Не удалось открыть камеру") },
            )
        }
        else -> Button(onClick = { permission.launch(Manifest.permission.CAMERA) }) {
            Text(copy("Allow camera access", "Разрешить доступ к камере"))
        }
    }
    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
}

@Composable
private fun CameraPreview(onFrame: (JSONObject) -> Unit, onCameraError: () -> Unit) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val frame by rememberUpdatedState(onFrame)
    val failed by rememberUpdatedState(onCameraError)
    val view = remember(context) { QrCameraView(context, { frame(it) }, { failed() }) }
    DisposableEffect(lifecycle, view) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> view.resume()
                Lifecycle.Event.ON_PAUSE -> view.pause()
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            view.dispose()
        }
    }
    AndroidView(factory = { view }, modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp).height(300.dp))
}

private class QrCameraView(
    context: Context,
    private val onFrame: (JSONObject) -> Unit,
    private val onError: () -> Unit,
) : SurfaceView(context), SurfaceHolder.Callback {
    private val decoder = Executors.newSingleThreadExecutor()
    private val decoding = AtomicBoolean()
    private var camera: Camera? = null
    private var surface: SurfaceHolder? = null
    private var resumed = false
    @Volatile private var disposed = false
    private var lastFrame = 0L

    private val generation = Native.resetQR()

    init { holder.addCallback(this) }

    fun resume() { resumed = true; startCamera() }
    fun pause() { resumed = false; releaseCamera() }
    fun dispose() {
        disposed = true
        pause()
        holder.removeCallback(this)
        decoder.shutdownNow()
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        surface = holder
        startCamera()
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        surface = null
        releaseCamera()
    }

    private fun startCamera() {
        val target = surface ?: return
        if (!resumed || disposed || camera != null) return
        try {
            val opened = Camera.open()
            camera = opened
            val parameters = opened.parameters
            if (parameters.supportedFocusModes?.contains(Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE) == true) {
                parameters.focusMode = Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE
            }
            val size = parameters.supportedPreviewSizes?.filter { it.width in 960..1280 }?.maxByOrNull { it.width }
                ?: parameters.previewSize
            parameters.setPreviewSize(size.width, size.height)
            opened.parameters = parameters
            val degrees = when (display?.rotation) { 1 -> 90; 2 -> 180; 3 -> 270; else -> 0 }
            val info = Camera.CameraInfo().apply { Camera.getCameraInfo(0, this) }
            opened.setDisplayOrientation((info.orientation - degrees + 360) % 360)
            opened.setPreviewDisplay(target)
            opened.setPreviewCallback { frame, _ -> decode(frame, size.width, size.height) }
            opened.startPreview()
        } catch (_: Exception) {
            releaseCamera()
            onError()
        }
    }

    private fun releaseCamera() {
        val opened = camera ?: return
        camera = null
        try {
            opened.setPreviewCallback(null)
            opened.stopPreview()
        } catch (_: RuntimeException) {
        } finally {
            opened.release()
        }
    }

    private fun decode(bytes: ByteArray?, width: Int, height: Int) {
        val now = SystemClock.elapsedRealtime()
        if (bytes == null || disposed || now - lastFrame < 80 || !decoding.compareAndSet(false, true)) return
        lastFrame = now
        val copy = bytes.clone()
        decoder.execute {
            try {
                val result = Native.qrFrame(generation, copy, width, height)
                if (result.isNotEmpty() && !disposed) post {
                    if (!disposed) onFrame(Settings.json(result))
                }
            } finally {
                decoding.set(false)
            }
        }
    }
}
