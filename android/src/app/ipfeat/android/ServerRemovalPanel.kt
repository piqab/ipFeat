package app.ipfeat.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

@Composable
internal fun ServerRemovalPanel(
    copy: Copy, settings: Settings, activation: AndroidActivation, tag: String, name: String,
    server: Settings.ManagedServer, routes: Map<String, String>, onBack: () -> Unit, onRemoved: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    var port by remember { mutableStateOf((server.sshPort ?: 22).toString()) }
    val ssh = port.toIntOrNull()
    var fingerprint by remember(ssh) { mutableStateOf(ssh?.let { settings.sshFingerprint(server.host, it) }) }
    var password by remember(ssh) { mutableStateOf("") }
    var replacement by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var confirmedRemoval by remember { mutableStateOf(false) }
    var confirm by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val inUse = settings.gatewayInUse(tag)
    val replacements = routes.filterKeys { it != tag }
    val validReplacement = !inUse || replacement in replacements

    fun remove() {
        val request = JSONObject().put("host", server.host).put("ssh_port", ssh)
            .put("instance", server.instance).put("fingerprint", fingerprint).put("password", password)
        password = ""
        confirm = false
        busy = true
        error = null
        scope.launch {
            withContext(NonCancellable) {
                if (!confirmedRemoval) {
                    val result = withContext(Dispatchers.IO) {
                        runCatching {
                            val proof = activation.proof()?.toString() ?: error(copy("Activation required", "Требуется активация"))
                            val response = Native.removeServer(IpFeatVpn.provisioningGeneration(), request.toString(), proof)
                            check(response.isEmpty()) { response }
                        }
                    }
                    request.remove("password")
                    if (result.isFailure) {
                        busy = false
                        error = result.exceptionOrNull()?.message ?: copy("Could not remove the server", "Не удалось удалить экземпляр")
                        return@withContext
                    }
                    confirmedRemoval = true
                }
                val failure = submitConfiguration { apply -> settings.removeGateway(tag, apply, replacement.ifEmpty { null }) }
                busy = false
                if (failure == null) onRemoved()
                else error = copy("Removed from VPS. Local changes were not saved: ${failure.message}",
                    "Экземпляр удалён с VPS. Локальные изменения не сохранены: ${failure.message}")
            }
        }
    }

    BackHandler(busy) {}
    PanelHeader(copy("Remove from VPS", "Удалить с VPS"), copy, back = if (busy) null else onBack)
    LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item {
            Text(name, style = MaterialTheme.typography.titleMedium)
            Text("${server.host} · ${server.instance}", style = MaterialTheme.typography.bodySmall)
        }
        if (!confirmedRemoval) {
            if (server.sshPort == null) item {
                OutlinedTextField(port, { port = it }, enabled = !busy, singleLine = true,
                    label = { Text(copy("SSH port", "Порт SSH")) },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number))
            }
            item {
                ServerSSHFields(copy, settings, activation, server.host, ssh, fingerprint, password, busy,
                    onTrust = { fingerprint = it }, onPassword = { password = it })
            }
        }
        if (inUse) item {
            RoutePicker(copy("Replacement route", "Маршрут взамен текущего"),
                mapOf("" to copy("Choose a route", "Выберите маршрут")) + replacements, replacement) {
                if (!busy) replacement = it
            }
        }
        item {
            Button(enabled = !busy && validReplacement && (confirmedRemoval || fingerprint != null && password.isNotEmpty()),
                colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error,
                    contentColor = MaterialTheme.colorScheme.onError),
                onClick = { if (confirmedRemoval) remove() else confirm = true }) {
                Text(when {
                    busy -> copy("Removing…", "Удаление…")
                    confirmedRemoval -> copy("Save local changes", "Сохранить локальные изменения")
                    else -> copy("Remove instance", "Удалить экземпляр")
                })
            }
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        }
    }
    if (confirm) AlertDialog(onDismissRequest = { confirm = false },
        title = { Text(copy("Remove this instance?", "Удалить этот экземпляр?")) },
        text = { Text(copy("ipFeat will stop and remove $name on ${server.host}. Other instances will stay running.",
            "ipFeat остановит и удалит $name на ${server.host}. Остальные экземпляры продолжат работать.")) },
        confirmButton = { TextButton(onClick = ::remove) { Text(copy("Remove", "Удалить")) } },
        dismissButton = { TextButton(onClick = { confirm = false }) { Text(copy("Cancel", "Отмена")) } })
}
