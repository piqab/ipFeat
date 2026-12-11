package app.ipfeat.android

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import org.json.JSONObject

internal const val DEFAULT_ROUTE = ":default:"

@Composable
internal fun EditRecord(
    copy: Copy, editor: RecordEditor, snapshot: JSONObject, apps: List<InstalledApp>,
    routes: Map<String, String>, settings: Settings, activation: AndroidActivation, traffic: List<RouteTraffic>, controlActive: Boolean, onClose: () -> Unit,
) {
    val id = editor.id
    val rules = snapshot.getJSONObject("rules")
    val groups = rules.getJSONObject("groups")
    val registered = rules.getJSONObject("apps")
    val domain = snapshot.getJSONObject("domains").optJSONObject(id.orEmpty())
    val gateway = snapshot.getJSONObject("outbounds").optJSONObject(id.orEmpty())
    val savedApp = registered.optJSONObject(id.orEmpty())
    val existing = id != null && (editor.section != Section.APPS || savedApp != null)
    val defaultRoute = id == DEFAULT_ROUTE
    val scope = rememberCoroutineScope()
    val protocols = mapOf("vless" to "VLESS", "vmess" to "VMess", "trojan" to "Trojan",
        "shadowsocks" to "Shadowsocks", "hysteria2" to "Hysteria2", "anytls" to "AnyTLS")
    var app by remember { mutableStateOf(id.orEmpty()) }
    var name by remember { mutableStateOf(when (editor.section) {
        Section.GROUPS, Section.IPS -> id.orEmpty()
        Section.ROUTES -> if (defaultRoute || id == null) "" else routes[id] ?: id
        Section.DOMAINS -> domain?.optJSONArray("domain")?.optString(0)
            ?: domain?.optJSONArray("domain_suffix")?.optString(0)?.trimStart('.').orEmpty()
        else -> ""
    }) }
    var route by remember { mutableStateOf(when (editor.section) {
        Section.APPS -> savedApp?.optString("route") ?: Settings.BLOCK
        Section.GROUPS -> groups.optString(id.orEmpty(), Settings.BLOCK)
        Section.ROUTES -> rules.optString("default", Settings.BLOCK)
        Section.IPS -> rules.getJSONObject("ips").optString(id.orEmpty(), Settings.BLOCK)
        Section.DOMAINS -> domain?.optString("outbound") ?: Settings.BLOCK
        else -> Settings.BLOCK
    }.let { if (settings.advanced() || it == Settings.DIRECT || it == Settings.BLOCK) it else Settings.BLOCK }) }
    var group by remember { mutableStateOf(savedApp?.optString("group").orEmpty()) }
    var local by remember { mutableStateOf(savedApp?.optBoolean("local") == true) }
    var suffix by remember { mutableStateOf(domain?.has("domain_suffix") == true) }
    var host by remember { mutableStateOf(gateway?.optString("server").orEmpty()) }
    var port by remember { mutableStateOf(gateway?.optString("server_port") ?: "443") }
    var protocol by remember { mutableStateOf(gateway?.optString("type") ?: "vless") }
    var options by remember { mutableStateOf(gateway?.let {
        JSONObject(it.toString()).apply { listOf("server", "server_port", "tag", "type").forEach(::remove) }.toString(2)
    } ?: "{\n  \"uuid\": \"\"\n}") }
    var members by remember { mutableStateOf(if (id == null) emptySet() else Settings.keys(registered)
        .filter { registered.getJSONObject(it).optString("group") == id }.toSet()) }
    var chooseMembers by remember { mutableStateOf(false) }
    var confirm by remember { mutableStateOf(false) }
    var remoteRemoval by remember { mutableStateOf(false) }
    var sharingRoute by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var query by remember { mutableStateOf("") }
    val fullConfig = editor.section == Section.DOMAINS || editor.section == Section.ROUTES && !defaultRoute
    val title = when {
        defaultRoute -> copy("Default route", "Маршрут по умолчанию")
        !existing -> copy("Add", "Добавить")
        else -> copy("Edit", "Изменить")
    }

    if (sharingRoute && id != null) {
        RouteSharePanel(copy, settings, id) { sharingRoute = false }
        return
    }

    val managedServer = if (editor.section == Section.ROUTES && id != null && !defaultRoute) settings.managedServer(id) else null
    if (remoteRemoval && id != null && managedServer != null) {
        ServerRemovalPanel(copy, settings, activation, id, routes[id] ?: id, managedServer, routes,
            onBack = { remoteRemoval = false }, onRemoved = onClose)
        return
    }

    fun execute(remove: Boolean = false) {
        busy = true
        error = null
        scope.launch {
            val failure = if (fullConfig) submitConfiguration { activate ->
                when (editor.section) {
                    Section.DOMAINS -> if (remove && id != null) settings.removeDomain(id, activate)
                        else settings.setDomain(id, name, suffix, route, activate)
                    Section.ROUTES -> if (remove && id != null) settings.removeGateway(id, activate) else {
                        val value = port.toIntOrNull()
                        require(value != null && value in 1..65535) { copy("Enter a valid port", "Введите корректный порт") }
                        settings.setGateway(id, name.trim(), protocol, host.trim(), value, options, activate)
                    }
                    else -> Unit
                }
            } else submitRules {
                when (editor.section) {
                    Section.APPS -> if (remove && id != null) settings.removeApp(id) else settings.setApp(app, route, group, local)
                    Section.GROUPS -> if (remove && id != null) settings.removeGroup(id)
                        else settings.setGroup(id, name.trim(), route, members)
                    Section.IPS -> if (remove && id != null) settings.removeIP(id) else settings.setIP(id, name.trim(), route)
                    Section.ROUTES -> settings.setDefault(route)
                    else -> Unit
                }
            }
            busy = false
            if (failure == null) onClose() else error = failure.message ?: copy("Could not save", "Не удалось сохранить")
        }
    }

    if (editor.section == Section.APPS && app.isEmpty() || chooseMembers) {
        val currentMembers = chooseMembers
        PanelHeader(if (currentMembers) copy("Group members", "Участники группы") else copy("Choose an app", "Выберите приложение"),
            copy, back = {
                if (currentMembers) { chooseMembers = false; query = "" } else onClose()
            })
        SearchApps(copy, query) { query = it }
        LazyColumn {
            val visible = apps.filter {
                (it.label.contains(query, ignoreCase = true) || it.id.contains(query, ignoreCase = true)) &&
                    (currentMembers || !registered.has(it.id))
            }
            items(visible, key = { it.id }) { entry ->
                if (currentMembers) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        AppIcon(entry.id)
                        Column(Modifier.weight(1f).padding(start = 6.dp)) {
                            Text(entry.label)
                            Text(entry.id, style = MaterialTheme.typography.labelSmall)
                        }
                        Checkbox(checked = entry.id in members, onCheckedChange = { checked ->
                            members = if (checked) members + entry.id else members - entry.id
                        })
                    }
                } else RecordRow(entry.label, entry.id, entry.id) { app = entry.id }
            }
        }
        return
    }

    PanelHeader(title, copy, back = if (busy) null else onClose)
    LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item {
            when (editor.section) {
                Section.APPS -> {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        AppIcon(app)
                        Text(apps.firstOrNull { it.id == app }?.label ?: app, Modifier.padding(start = 6.dp))
                    }
                    RouteTrafficDetails(copy, traffic, routes, controlActive)
                    RoutePicker(copy("Personal route", "Личный маршрут"), settings.routeOptions(true), route) { route = it }
                    if (settings.advanced()) RoutePicker(copy("Group", "Группа"),
                        mapOf("" to copy("No group", "Без группы")) + Settings.keys(groups).associateWith { it },
                        group) { group = it }
                    CheckField(copy("Local networks directly", "Локальные сети напрямую"), local) { local = it }
                }
                Section.GROUPS -> {
                    Field(copy("Name", "Название"), name) { name = it }
                    RoutePicker(copy("Group route", "Маршрут группы"), routes, route) { route = it }
                    OutlinedButton(onClick = { chooseMembers = true }) { Text(copy("Group members", "Участники группы")) }
                    members.sortedBy { key -> apps.firstOrNull { it.id == key }?.label ?: key }.forEach { key ->
                        RecordRow(apps.firstOrNull { it.id == key }?.label ?: key, key, key) { chooseMembers = true }
                    }
                }
                Section.ROUTES -> if (defaultRoute) {
                    RoutePicker(copy("Route", "Маршрут"), routes, route) { route = it }
                } else {
                    Field(copy("Name", "Название"), name) { name = it }
                    RoutePicker(copy("Protocol", "Протокол"), protocols, protocol) { value ->
                        protocol = value
                        options = when (value) {
                            "vless", "vmess" -> "{\n  \"uuid\": \"\"\n}"
                            "shadowsocks" -> "{\n  \"method\": \"aes-128-gcm\",\n  \"password\": \"\"\n}"
                            else -> "{\n  \"password\": \"\"\n}"
                        }
                    }
                    Field(copy("Server IPv4", "IPv4 сервера"), host) { host = it }
                    Field(copy("Port", "Порт"), port) { port = it }
                    OutlinedTextField(options, { options = it }, Modifier.fillMaxWidth(), minLines = 3,
                        label = { Text(copy("Protocol options (JSON)", "Параметры протокола (JSON)")) })
                }
                Section.DOMAINS -> {
                    Field(copy("Domain", "Домен"), name) { name = it }
                    CheckField(copy("Subdomains", "Поддомены"), suffix) { suffix = it }
                    RoutePicker(copy("Route", "Маршрут"), routes, route) { route = it }
                }
                Section.IPS -> {
                    Field(copy("IPv4 address", "IPv4-адрес"), name) { name = it }
                    RoutePicker(copy("Route", "Маршрут"), routes, route) { route = it }
                }
                Section.REQUESTS, Section.DIAGNOSTICS -> Unit
            }
        }
        item {
            val valid = when (editor.section) {
                Section.APPS -> app.isNotBlank()
                Section.ROUTES -> defaultRoute || name.isNotBlank() && host.isNotBlank() && port.isNotBlank()
                else -> name.isNotBlank()
            }
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            if (confirm) {
                Text(copy("Delete this entry?", "Удалить запись?"))
                TextButton(onClick = { execute(remove = true) }, enabled = !busy) { Text(copy("Delete", "Удалить")) }
                TextButton(onClick = { confirm = false }, enabled = !busy) { Text(copy("Cancel", "Отмена")) }
            } else {
                Button(onClick = { execute() }, enabled = !busy && valid) { Text(copy("Save", "Сохранить")) }
                if (existing && !defaultRoute) {
                    TextButton(onClick = { confirm = true }, enabled = !busy) {
                        Text(if (managedServer != null) copy("Remove locally", "Удалить локально") else copy("Delete", "Удалить"))
                    }
                    if (gateway != null && editor.section == Section.ROUTES) {
                        TextButton(onClick = { sharingRoute = true }, enabled = !busy) {
                            Text(copy("Share", "Поделиться"))
                        }
                    }
                    if (managedServer != null) {
                        TextButton(onClick = { remoteRemoval = true }, enabled = !busy) {
                            Text(copy("Remove from VPS", "Удалить с VPS"))
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun RequestEditor(
    copy: Copy, request: IpFeatVpn.RouteRequest, appLabel: String,
    routes: Map<String, String>, onClose: () -> Unit,
) {
    var route by remember { mutableStateOf(Settings.BLOCK) }
    fun answer(tag: String, save: Boolean) {
        IpFeatVpn.decide(request, tag, save)
        onClose()
    }

    PanelHeader(copy("Choose a route", "Выбрать маршрут"), copy, back = { answer(Settings.BLOCK, false) })
    LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item {
            if (request.identity.isNotEmpty()) Row(verticalAlignment = Alignment.CenterVertically) {
                AppIcon(request.identity)
                Text(appLabel, Modifier.padding(start = 6.dp))
            } else Text(appLabel)
            Text(request.destination, style = MaterialTheme.typography.bodySmall)
            RoutePicker(copy("Route", "Маршрут"), routes, route) { route = it }
        }
        item {
            if (request.identity.isNotEmpty()) {
                Button(onClick = { answer(route, true) }) { Text(copy("Save route", "Сохранить маршрут")) }
            }
        }
        item {
            OutlinedButton(onClick = { answer(route, false) }) { Text(copy("Once", "На один раз")) }
        }
        item {
            TextButton(onClick = { answer(IpFeatVpn.CONFIGURED, false) }) {
                Text(copy("Use configured route", "По настроенному маршруту"))
            }
        }
        item {
            TextButton(onClick = { answer(Settings.BLOCK, false) }) { Text(copy("Dismiss request", "Закрыть запрос")) }
        }
    }
}

@Composable
private fun Field(label: String, value: String, onEdit: (String) -> Unit) {
    OutlinedTextField(value, onEdit, Modifier.fillMaxWidth(), label = { Text(label) }, singleLine = true)
}

@Composable
private fun CheckField(label: String, checked: Boolean, onEdit: (Boolean) -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Checkbox(checked = checked, onCheckedChange = onEdit)
        Text(label)
    }
}

@Composable
internal fun RoutePicker(label: String, options: Map<String, String>, value: String, onSelect: (String) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().padding(top = 6.dp)) {
        Text(label, style = MaterialTheme.typography.labelMedium)
        OutlinedButton(onClick = { expanded = true }, modifier = Modifier.fillMaxWidth()) {
            Text(options[value] ?: options[Settings.BLOCK] ?: value)
        }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            options.forEach { (key, title) ->
                DropdownMenuItem(text = { Text(title) }, onClick = { expanded = false; onSelect(key) })
            }
        }
    }
}
