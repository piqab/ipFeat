package app.ipfeat.android

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.text.DateFormat
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

@Composable
internal fun ConnectionLogPanel(
    copy: Copy, store: ConnectionLogStore, enabled: Boolean, routes: Map<String, String>,
    appLabels: Map<String, String>, onToggle: (Boolean) -> Unit,
    showSpeedInShade: Boolean, onSpeedInShade: (Boolean) -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val writeFailed by store.writeFailed.collectAsState()
    var rows by remember { mutableStateOf<List<JSONObject>>(emptyList()) }
    var exporting by remember { mutableStateOf(false) }
    var exportMessage by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(store, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            store.revision.collect {
                rows = withContext(Dispatchers.IO) { store.read() }
            }
        }
    }

    fun logFileName(): String {
        val date = SimpleDateFormat("yyyy-MM-dd-HHmmss", Locale.ROOT).format(Date())
        return "ipfeat-connections-$date.jsonl"
    }

    val export = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("text/plain")) { uri ->
        if (uri != null) {
            exporting = true
            exportMessage = null
            scope.launch {
                IpFeatVpn.flushConnectionLog()
                val result = withContext(Dispatchers.IO) { runCatching { store.export(uri) } }
                exporting = false
                exportMessage = if (result.isSuccess) copy("Log saved", "Журнал сохранён")
                    else copy("Could not save the log", "Не удалось сохранить журнал")
            }
        }
    }

    PanelHeader(copy("Diagnostics", "Диагностика"), copy)
    ControlOption(
        copy("Show current app speed in notifications", "Показывать скорость текущего приложения в шторке"),
        showSpeedInShade, onSpeedInShade,
    )
    HorizontalDivider()
    ControlOption(copy("Detailed connection log", "Подробный журнал соединений"), enabled, onToggle)
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        TextButton(onClick = { export.launch(logFileName()) }, enabled = !exporting && rows.isNotEmpty()) {
            Text(copy("Save log", "Сохранить журнал"))
        }
        TextButton(onClick = {
            exporting = true
            exportMessage = null
            scope.launch {
                IpFeatVpn.flushConnectionLog()
                val result = runCatching {
                    shareExport(context, "log_exports", logFileName(), "text/plain",
                        copy("Share log", "Поделиться журналом")) { store.writeExport(it.outputStream()) }
                }
                exporting = false
                exportMessage = result.exceptionOrNull()?.let { copy("Could not share the log", "Не удалось поделиться журналом") }
            }
        }, enabled = !exporting && rows.isNotEmpty()) {
            Text(copy("Share log", "Поделиться журналом"))
        }
    }
    exportMessage?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
    if (writeFailed) Text(copy("Could not write the log", "Не удалось записать журнал"), color = MaterialTheme.colorScheme.error)

    val formatter = remember(copy("en", "ru")) {
        DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.MEDIUM, Locale.forLanguageTag(copy("en", "ru")))
    }
    LazyColumn(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (rows.isEmpty()) item { Text(copy("No entries", "Записей пока нет")) }
        items(rows) { row ->
            val at = formatter.format(Date(row.optLong("at")))
            val statusKey = row.optString("status")
            if (statusKey == "dropped") {
                val count = row.optLong("dropped")
                Text("$at · ${copy("Entries dropped: $count", "Пропущено записей: $count")}",
                    Modifier.padding(vertical = 6.dp), color = MaterialTheme.colorScheme.error)
            } else {
                val owner = row.optString("app")
                val app = if (owner.isEmpty()) copy("Unknown app", "Приложение не определено") else appLabels[owner] ?: owner
                val destination = row.optString("destination")
                val protocol = row.optString("protocol")
                val configured = row.optString("configured")
                val route = row.optString("route")
                val reason = routeReason(copy, row.optString("reason"))
                val status = when (statusKey) {
                    "started" -> copy("Intercepted", "Перехвачено")
                    "connecting" -> copy("Connecting", "Подключение")
                    "connected" -> copy("Connected", "Подключено")
                    "blocked" -> copy("Blocked", "Заблокировано")
                    "failed" -> copy("Connection error", "Ошибка соединения")
                    "cancelled" -> copy("Cancelled", "Прервано")
                    "closed" -> copy("Closed", "Закрыто")
                    else -> statusKey
                }
                fun routeLabel(tag: String) = when (tag) {
                    "system_dns" -> copy("System DNS · Direct", "Системный DNS · Напрямую")
                    else -> routes[tag] ?: tag
                }
                Text("$app · #${row.optLong("id")}", style = MaterialTheme.typography.titleSmall)
                Text("$at · $protocol · $destination", style = MaterialTheme.typography.bodySmall)
                Text(status, style = MaterialTheme.typography.bodySmall)
                if (configured.isNotEmpty()) Text(
                    copy("Configured · ${routeLabel(configured)}", "Настроен · ${routeLabel(configured)}"),
                    style = MaterialTheme.typography.bodySmall,
                )
                if (route.isNotEmpty()) {
                    val label = if (statusKey == "connecting" || statusKey == "failed") copy("Attempted", "Попытка")
                        else copy("Applied", "Применён")
                    Text(listOf(label, routeLabel(route), reason).filter { it.isNotEmpty() }.joinToString(" · "),
                        style = MaterialTheme.typography.bodySmall)
                }
                if (statusKey in listOf("failed", "cancelled", "closed")) {
                    val unit = copy("B", "Б")
                    Text("↓ ${row.optLong("down")} $unit   ↑ ${row.optLong("up")} $unit",
                        style = MaterialTheme.typography.bodySmall)
                }
                row.optString("error").takeIf { it.isNotEmpty() }?.let {
                    Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
                }
            }
            HorizontalDivider(Modifier.padding(top = 6.dp))
        }
    }
}
