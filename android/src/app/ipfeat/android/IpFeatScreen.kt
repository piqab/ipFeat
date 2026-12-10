package app.ipfeat.android

import android.content.Context
import android.content.pm.PackageManager
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Email
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.List
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationRail
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.graphics.drawable.toBitmap
import org.json.JSONObject
import kotlin.coroutines.resume
import kotlin.coroutines.suspendCoroutine

internal class Copy(private val english: Boolean) {
    operator fun invoke(en: String, ru: String): String = if (english) en else ru
}

internal enum class Section(val english: String, val russian: String) {
    APPS("Apps", "Приложения"),
    GROUPS("Groups", "Группы"),
    ROUTES("Routes", "Маршруты"),
    DOMAINS("Domains", "Домены"),
    REQUESTS("Requests", "Запросы"),
    IPS("IP addresses", "IP-адреса"),
}

internal data class RecordEditor(val section: Section, val id: String? = null)
internal data class InstalledApp(val id: String, val label: String)

private val primaryLight = lightColorScheme(
    primary = Color(0xff5d3c97), primaryContainer = Color(0xffe9defc), onPrimaryContainer = Color(0xff29164a),
    secondaryContainer = Color(0xffe9defc), surface = Color(0xfffcf9ff), surfaceContainer = Color(0xfff2eef9),
)
private val primaryDark = darkColorScheme(
    primary = Color(0xffd6baff), primaryContainer = Color(0xff3d2e58), onPrimaryContainer = Color(0xffecdfff),
    secondaryContainer = Color(0xff3d2e58), surface = Color(0xff171520), surfaceContainer = Color(0xff211e2c),
)
private val nav = listOf(
    Section.APPS to Icons.Default.Home,
    Section.GROUPS to Icons.Default.List,
    Section.ROUTES to Icons.Default.Share,
    Section.DOMAINS to Icons.Default.Search,
    Section.REQUESTS to Icons.Default.Email,
)

@Suppress("DEPRECATION")
internal fun installedApps(context: Context): List<InstalledApp> = context.packageManager.getInstalledApplications(0)
    .filter { it.packageName != context.packageName }
    .map { InstalledApp(it.packageName, context.packageManager.getApplicationLabel(it).toString()) }
    .sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.label })

@Composable
internal fun AppIcon(app: String, modifier: Modifier = Modifier) {
    val context = LocalContext.current
    val bitmap = remember(context, app) {
        try {
            context.packageManager.getApplicationIcon(app).toBitmap(96, 96).asImageBitmap()
        } catch (_: PackageManager.NameNotFoundException) {
            null
        } catch (_: IllegalArgumentException) {
            null
        }
    }
    if (bitmap == null) {
        Icon(Icons.Default.Home, contentDescription = null, modifier = modifier.size(32.dp),
            tint = MaterialTheme.colorScheme.primary)
    } else {
        Image(bitmap, contentDescription = null, modifier = modifier.size(32.dp))
    }
}

internal suspend fun submitRules(edit: () -> Unit): Throwable? = suspendCoroutine { callback ->
    IpFeatVpn.applySettings(callback::resume, edit)
}

internal suspend fun submitConfiguration(edit: ((String) -> Unit) -> Unit): Throwable? = suspendCoroutine { callback ->
    IpFeatVpn.applyConfiguration(callback::resume, edit)
}

@Composable
internal fun IpFeatScreen(revision: Int, settings: Settings, onLanguage: () -> Unit, onToggle: () -> Unit) {
    val context = LocalContext.current
    val snapshot = remember(revision) { settings.snapshot() }
    val english = remember(revision) { settings.english() }
    val copy = Copy(english)
    val routes = remember(revision) { settings.routeOptions(false) }
    val apps = remember(context, revision) { installedApps(context) }
    val labels = remember(apps) { apps.associate { it.id to it.label } }
    val rules = snapshot.getJSONObject("rules")
    val requests = remember(revision) { IpFeatVpn.requests() }
    var section by rememberSaveable { mutableStateOf(Section.APPS.name) }
    var editor by remember { mutableStateOf<RecordEditor?>(null) }
    var scanning by rememberSaveable { mutableStateOf(false) }
    var requestId by remember { mutableStateOf<Long?>(null) }
    var dismissedId by remember { mutableStateOf<Long?>(null) }
    val selected = Section.valueOf(section)
    fun name(id: String) = labels[id] ?: id.ifEmpty { copy("Unknown IPv4 connection", "Неопознанное IPv4-соединение") }
    fun route(tag: String) = routes[tag] ?: copy("No network", "Без сети")
    fun closePanel() {
        editor = null
        scanning = false
        if (requestId != null) dismissedId = requestId
        requestId = null
    }

    LaunchedEffect(requests, editor, scanning, requestId) {
        if (requestId != null && requests.none { it.id == requestId }) requestId = null
        if (editor == null && !scanning && requestId == null) {
            requests.firstOrNull { it.id != dismissedId && !it.answer.isDone }?.let { requestId = it.id }
        }
    }

    fun leavePanel() {
        requests.firstOrNull { it.id == requestId }?.let { IpFeatVpn.decide(it, Settings.BLOCK, false) }
        closePanel()
    }

    BackHandler(enabled = editor != null || scanning || requestId != null) { leavePanel() }

    MaterialTheme(colorScheme = if (isSystemInDarkTheme()) primaryDark else primaryLight) {
        Surface(Modifier.fillMaxSize()) {
            Column(Modifier.fillMaxSize().padding(WindowInsets.safeDrawing.asPaddingValues())) {
                Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    Text("ipFeat", style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
                    TextButton(onClick = onLanguage) { Text(if (english) "RU" else "EN") }
                }
                Surface(
                    Modifier.fillMaxWidth().padding(start = 12.dp, end = 12.dp, bottom = 12.dp),
                    color = MaterialTheme.colorScheme.primaryContainer,
                    shape = MaterialTheme.shapes.large,
                ) {
                    Row(Modifier.padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(copy("App control", "Контроль приложений"), style = MaterialTheme.typography.titleMedium)
                            val status = when {
                                IpFeatVpn.status.isNotEmpty() -> IpFeatVpn.status
                                IpFeatVpn.active() -> copy("On", "Включён")
                                IpFeatVpn.running() -> copy("Starting…", "Запуск…")
                                else -> copy("Off", "Выключен")
                            }
                            Text(status, style = MaterialTheme.typography.bodySmall)
                        }
                        Switch(checked = IpFeatVpn.running(), onCheckedChange = { onToggle() })
                    }
                }
                Row(Modifier.fillMaxSize()) {
                    NavigationRail(
                        Modifier.width(88.dp),
                        containerColor = MaterialTheme.colorScheme.surfaceContainer,
                        windowInsets = WindowInsets(0, 0, 0, 0),
                    ) {
                        nav.forEach { (tab, icon) ->
                            NavigationRailItem(
                                selected = selected == tab,
                                onClick = { leavePanel(); section = tab.name },
                                icon = { Icon(icon, contentDescription = null) },
                                label = {
                                    Text(copy(tab.english, tab.russian), maxLines = 2, textAlign = TextAlign.Center,
                                        style = MaterialTheme.typography.labelSmall)
                                },
                            )
                        }
                    }
                    val activeRequest = requests.firstOrNull { it.id == requestId }
                    val editing = editor
                    Column(Modifier.weight(1f).fillMaxSize().padding(horizontal = 10.dp)) {
                        when {
                            scanning -> QrPanel(copy, settings, ::closePanel)
                            activeRequest != null -> key(activeRequest.id) {
                                RequestEditor(copy, activeRequest, name(activeRequest.identity), routes, ::closePanel)
                            }
                            editing != null -> key(editing) {
                                EditRecord(copy, editing, snapshot, apps, routes, settings, ::closePanel)
                            }
                            else -> {
                                val add: (() -> Unit)? = if (selected == Section.REQUESTS) null else {
                                    { editor = RecordEditor(selected) }
                                }
                                PanelHeader(copy(selected.english, selected.russian), add = add, copy = copy)
                                LazyColumn(Modifier.weight(1f)) {
                                    when (selected) {
                                        Section.APPS -> {
                                            val registered = rules.getJSONObject("apps")
                                            val listed = Settings.keys(registered).sortedBy(::name)
                                            items(listed, key = { it }) { id ->
                                                val record = registered.getJSONObject(id)
                                                val tag = record.optString("route")
                                                val group = record.optString("group")
                                                val caption = when {
                                                    tag.isNotEmpty() -> route(tag)
                                                    group.isNotEmpty() -> "$group · ${route(rules.getJSONObject("groups").optString(group))}"
                                                    record.optBoolean("local") -> copy("Local networks", "Локальные сети")
                                                    else -> copy("Domain rule or no network", "Доменное правило или без сети")
                                                }
                                                RecordRow(name(id), caption, id) { editor = RecordEditor(selected, id) }
                                            }
                                            if (listed.isEmpty()) item { EmptyList(copy) }
                                        }
                                        Section.GROUPS -> {
                                            val groups = rules.getJSONObject("groups")
                                            val registered = rules.getJSONObject("apps")
                                            val listed = Settings.keys(groups).sorted()
                                            items(listed, key = { it }) { id ->
                                                val members = Settings.keys(registered).filter { registered.getJSONObject(it).optString("group") == id }
                                                RecordRow(id, route(groups.optString(id)), members = members) { editor = RecordEditor(selected, id) }
                                            }
                                            if (listed.isEmpty()) item { EmptyList(copy) }
                                        }
                                        Section.ROUTES -> {
                                            item {
                                                RecordRow(copy("Default route", "Маршрут по умолчанию"), route(rules.optString("default"))) {
                                                    editor = RecordEditor(selected, DEFAULT_ROUTE)
                                                }
                                            }
                                            val outbounds = snapshot.getJSONObject("outbounds")
                                            val listed = Settings.keys(outbounds).filter { it != Settings.DIRECT }
                                            items(listed, key = { it }) { id ->
                                                val outbound = outbounds.getJSONObject(id)
                                                RecordRow(routes[id] ?: id, "${outbound.optString("type").uppercase()} · ${outbound.optString("server")}:${outbound.optInt("server_port")}") {
                                                    editor = RecordEditor(selected, id)
                                                }
                                            }
                                            item {
                                                Button(onClick = { scanning = true }, Modifier.padding(top = 12.dp)) {
                                                    Text(copy("Scan QR", "Сканировать QR"))
                                                }
                                            }
                                        }
                                        Section.DOMAINS -> {
                                            val domains = snapshot.getJSONObject("domains")
                                            val listed = Settings.keys(domains).sorted()
                                            items(listed, key = { "domain:$it" }) { id ->
                                                val rule = domains.getJSONObject(id)
                                                val pattern = rule.optJSONArray("domain")?.optString(0)
                                                    ?: "*.${rule.optJSONArray("domain_suffix")?.optString(0)?.trimStart('.').orEmpty()}"
                                                RecordRow(pattern, route(rule.optString("outbound"))) { editor = RecordEditor(selected, id) }
                                            }
                                            if (listed.isEmpty()) item { EmptyList(copy) }
                                            item {
                                                PanelHeader(copy("IP addresses", "IP-адреса"),
                                                    add = { editor = RecordEditor(Section.IPS) }, copy = copy)
                                            }
                                            val ips = rules.getJSONObject("ips")
                                            items(Settings.keys(ips).sorted(), key = { "ip:$it" }) { id ->
                                                RecordRow(id, route(ips.optString(id))) { editor = RecordEditor(Section.IPS, id) }
                                            }
                                        }
                                        Section.REQUESTS -> {
                                            items(requests, key = { it.id }) { request ->
                                                RecordRow(name(request.identity), request.destination, request.identity.ifEmpty { null }) {
                                                    requestId = request.id
                                                }
                                            }
                                            if (requests.isEmpty()) item { EmptyList(copy) }
                                            item {
                                                RequestPreferences(copy, rules, settings)
                                            }
                                        }
                                        Section.IPS -> Unit
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun PanelHeader(title: String, copy: Copy, back: (() -> Unit)? = null, add: (() -> Unit)? = null) {
    Row(Modifier.fillMaxWidth().padding(vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        if (back != null) TextButton(onClick = back, contentPadding = androidx.compose.foundation.layout.PaddingValues(4.dp)) {
            Text(copy("Back", "Назад"))
        }
        Text(title, Modifier.weight(1f).padding(horizontal = 3.dp), style = MaterialTheme.typography.titleMedium)
        if (add != null) TextButton(onClick = add, contentPadding = androidx.compose.foundation.layout.PaddingValues(4.dp)) {
            Icon(Icons.Default.Add, contentDescription = copy("Add", "Добавить"))
        }
    }
}

@Composable
internal fun RecordRow(label: String, detail: String, app: String? = null, members: List<String> = emptyList(), onClick: () -> Unit) {
    Surface(onClick = onClick, color = MaterialTheme.colorScheme.surface) {
        ListItem(
            headlineContent = { Text(label, maxLines = 2, overflow = TextOverflow.Ellipsis) },
            supportingContent = {
                Column {
                    Text(detail, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    if (members.isNotEmpty()) Row(Modifier.padding(top = 4.dp), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        members.take(4).forEach { AppIcon(it) }
                        if (members.size > 4) Text("+${members.size - 4}", Modifier.align(Alignment.CenterVertically))
                    }
                }
            },
            leadingContent = if (app == null) null else ({ AppIcon(app) }),
            colors = ListItemDefaults.colors(containerColor = Color.Transparent),
        )
    }
    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
}

@Composable private fun EmptyList(copy: Copy) {
    Text(copy("The list is empty", "Список пуст"), Modifier.padding(vertical = 12.dp),
        color = MaterialTheme.colorScheme.onSurfaceVariant)
}

@Composable
private fun RequestPreferences(copy: Copy, rules: JSONObject, settings: Settings) {
    val entries = listOf(
        "unknown" to copy("Ask for new apps", "Спрашивать для новых приложений"),
        "every" to copy("Ask for every connection", "Спрашивать для каждого соединения"),
        "unattributed" to copy("Ask for unknown IPv4 connections", "Спрашивать для неопознанных IPv4-соединений"),
    )
    Spacer(Modifier.height(12.dp))
    entries.forEach { (key, label) ->
        ListItem(
            headlineContent = { Text(label) },
            trailingContent = {
                Checkbox(checked = rules.optBoolean(key), onCheckedChange = { value ->
                    IpFeatVpn.applySettings({}, { settings.setOption(key, value) })
                })
            },
            colors = ListItemDefaults.colors(containerColor = Color.Transparent),
        )
    }
}

@Composable
internal fun SearchApps(copy: Copy, query: String, onQuery: (String) -> Unit) {
    OutlinedTextField(query, onQuery, Modifier.fillMaxWidth(), singleLine = true,
        label = { Text(copy("Find an app", "Найти приложение")) })
}
