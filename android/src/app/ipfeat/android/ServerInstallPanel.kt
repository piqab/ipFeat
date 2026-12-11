package app.ipfeat.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

private data class ServerGateway(val name: String, val outbound: JSONObject, val server: Settings.ManagedServer)

@Composable
internal fun ServerInstallPanel(copy: Copy, settings: Settings, activation: AndroidActivation, onClose: () -> Unit) {
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    var name by remember { mutableStateOf("") }
    val protocols = mapOf("shadowsocks" to "Shadowsocks 2022", "vless" to "VLESS", "vmess" to "VMess",
        "trojan" to "Trojan", "hysteria2" to "Hysteria2", "anytls" to "AnyTLS")
    var protocol by remember { mutableStateOf("shadowsocks") }
    var showProtocols by remember { mutableStateOf(false) }
    var host by remember { mutableStateOf("") }
    var port by remember { mutableStateOf("22") }
    var serverPort by remember { mutableStateOf("8443") }
    val ssh = port.toIntOrNull()
    val hostAddress = host.trim()
    var fingerprint by remember(hostAddress, ssh) { mutableStateOf(ssh?.let { settings.sshFingerprint(hostAddress, it) }) }
    var password by remember(hostAddress, ssh) { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var remoteGateway by remember { mutableStateOf<ServerGateway?>(null) }
    var error by remember { mutableStateOf<String?>(null) }

    suspend fun saveGateway(result: ServerGateway): Throwable? = submitConfiguration { apply ->
        settings.setGateway(result.outbound.getString("tag"), result.name, result.outbound.getString("type"),
            result.outbound.getString("server"), result.outbound.getInt("server_port"), result.outbound.toString(), apply, result.server)
    }

    BackHandler(enabled = busy) {}
    PanelHeader(copy("Install on server", "Установить на сервер"), copy, back = if (busy) null else onClose)
    val destination = serverPort.toIntOrNull()
    LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item {
            Text(copy("Debian or Ubuntu · ipFeat server · SSH login root",
                "Debian или Ubuntu · сервер ipFeat · вход по SSH как root"), style = MaterialTheme.typography.bodySmall)
        }
        item {
            OutlinedButton(onClick = { showProtocols = true }, enabled = !busy) {
                Text(protocols.getValue(protocol))
            }
            DropdownMenu(expanded = showProtocols, onDismissRequest = { showProtocols = false }) {
                protocols.forEach { (key, label) ->
                    DropdownMenuItem(text = { Text(label) }, onClick = { protocol = key; showProtocols = false })
                }
            }
        }
        item { ServerField(copy("Gateway name", "Название шлюза"), name, busy) { name = it } }
        item { ServerField(copy("Server IPv4", "IPv4 сервера"), host, busy) { host = it } }
        item { ServerField(copy("SSH port", "Порт SSH"), port, busy, KeyboardType.Number) { port = it } }
        item { ServerField(copy("Service port", "Порт сервиса"), serverPort, busy, KeyboardType.Number) { serverPort = it } }
        if (remoteGateway == null) item {
            ServerSSHFields(copy, settings, activation, hostAddress, ssh, fingerprint, password, busy,
                onTrust = { fingerprint = it }, onPassword = { password = it })
        }
        item {
            val pending = remoteGateway
            Button(onClick = {
                busy = true
                error = null
                val displayedName = name.trim().ifEmpty { "${protocols.getValue(protocol)} · $hostAddress:$destination" }
                val request = JSONObject().put("host", hostAddress).put("ssh_port", ssh)
                    .put("service_port", destination).put("protocol", protocol).put("fingerprint", fingerprint).put("password", password)
                password = ""
                scope.launch {
                    withContext(NonCancellable) {
                        val ready = pending ?: try {
                            val result = withContext(Dispatchers.IO) {
                                val proof = activation.proof()?.toString() ?: error(copy("Activation required", "Требуется активация"))
                                val amd64 = context.assets.open("ipfeat-server-linux-amd64.gz.bin").use { it.readBytes() }
                                val arm64 = context.assets.open("ipfeat-server-linux-arm64.gz.bin").use { it.readBytes() }
                                Native.installServer(IpFeatVpn.provisioningGeneration(), request.toString(), proof, amd64, arm64)
                            }
                            if (!result.startsWith("{")) error(result)
                            val installed = JSONObject(result)
                            ServerGateway(displayedName, installed.getJSONObject("outbound"),
                                Settings.ManagedServer(installed.getString("instance"), hostAddress, ssh))
                        } catch (failure: Exception) {
                            busy = false
                            error = failure.message
                            return@withContext
                        } finally {
                            request.remove("password")
                        }
                        remoteGateway = ready
                        val failure = saveGateway(ready)
                        busy = false
                        if (failure == null) onClose() else {
                            error = copy("Server installed. Could not save the gateway: ${failure.message}",
                                "Сервер установлен. Не удалось сохранить шлюз: ${failure.message}")
                        }
                    }
                }
            }, enabled = !busy && (pending != null ||
                hostAddress.isNotBlank() && ssh in 1..65535 && destination in 1..65535 && (protocol == "hysteria2" || ssh != destination) &&
                    fingerprint != null && password.isNotEmpty())) {
                Text(when {
                    busy -> copy("Installing…", "Установка…")
                    pending != null -> copy("Save gateway", "Сохранить шлюз")
                    else -> copy("Install and add gateway", "Установить и добавить шлюз")
                })
            }
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        }
    }
}

@Composable
private fun ServerField(label: String, value: String, busy: Boolean, keyboard: KeyboardType = KeyboardType.Text,
                        onEdit: (String) -> Unit) {
    OutlinedTextField(value, onEdit, Modifier.fillMaxWidth(), enabled = !busy, singleLine = true,
        label = { Text(label) }, keyboardOptions = KeyboardOptions(keyboardType = keyboard))
}
