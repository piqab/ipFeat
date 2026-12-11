package app.ipfeat.android

import android.content.Context
import dagger.hilt.android.qualifiers.ApplicationContext
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton

@Singleton
class Settings @Inject constructor(@ApplicationContext context: Context, private val activation: AndroidActivation) {
    private val prefs = context.getSharedPreferences("routing", Context.MODE_PRIVATE)
    private val sshTrust = context.getSharedPreferences("ssh_trust", Context.MODE_PRIVATE)
    private var state = json(prefs.getString("state", "{}") ?: "{}").apply {
        ensureObject("outbounds")
        ensureObject("names")
        ensureObject("domains")
        ensureObject("managed_servers")
        ensureObject("rules").apply {
            ensureObject("apps")
            ensureObject("groups")
            ensureObject("ips")
            remove("unattributed")
            if (!has("default")) put("default", BLOCK)
            if (!has("unknown")) put("unknown", true)
        }
    }

    @Synchronized fun snapshot(): JSONObject = JSONObject(state.toString())
    @Synchronized fun configuration(): String = configuration(state)
    @Synchronized fun rules(): String = state.getJSONObject("rules").toString()
    fun advanced(): Boolean = activation.enabled()
    fun requireAdvanced() { check(advanced()) { text("Activation required", "Требуется активация") } }
    private fun requireRoute(tag: String) {
        if (tag != DIRECT && tag != BLOCK) requireAdvanced()
    }

    fun english(): Boolean = prefs.getBoolean("english", java.util.Locale.getDefault().language != "ru")
    fun setEnglish(value: Boolean) { prefs.edit().putBoolean("english", value).apply() }
    fun forceLightTheme(): Boolean = prefs.getBoolean("light_theme", false)
    fun setForceLightTheme(value: Boolean) { prefs.edit().putBoolean("light_theme", value).apply() }
    fun showSpeedInShade(): Boolean = prefs.getBoolean("show_speed_in_shade", false)
    fun setShowSpeedInShade(value: Boolean) { prefs.edit().putBoolean("show_speed_in_shade", value).apply() }
    fun controlEnabled(): Boolean = prefs.getBoolean("control_enabled", false)
    fun setControlEnabled(value: Boolean) { prefs.edit().putBoolean("control_enabled", value).apply() }
    fun connectionLogEnabled(): Boolean = prefs.getBoolean("connection_log", false)
    fun setConnectionLogEnabled(value: Boolean) { prefs.edit().putBoolean("connection_log", value).apply() }
    fun sshFingerprint(host: String, port: Int): String? = sshTrust.getString("$host:$port", null)

    @Synchronized fun trustSSH(host: String, port: Int, fingerprint: String) {
        val known = sshFingerprint(host, port)
        check(known == null || known == fingerprint)
        check(sshTrust.edit().putString("$host:$port", fingerprint).commit()) {
            text("Could not save the trusted SSH key", "Не удалось сохранить доверенный ключ SSH")
        }
    }

    fun text(en: String, ru: String): String = if (english()) en else ru

    private fun configuration(saved: JSONObject): String = JSONObject().apply {
        for (name in listOf("outbounds", "domains")) {
            val source = saved.getJSONObject(name)
            val values = JSONArray()
            keys(source).forEach { values.put(source.get(it)) }
            put(name, values)
        }
        put("rules", saved.getJSONObject("rules"))
        activation.proof()?.let { put("activation", it) }
    }.toString()

    @Synchronized fun importProfile(name: String, text: String, apply: (String) -> Unit) {
        requireAdvanced()
        val profile = JSONObject(text)
        val tag = profile.getJSONObject("route").getString("final")
        val outbounds = profile.getJSONArray("outbounds")
        val selected = (0 until outbounds.length()).asSequence().map(outbounds::getJSONObject)
            .firstOrNull { it.optString("tag") == tag }
        if (selected == null || tag.isEmpty() || tag == BLOCK || selected.getString("type") in setOf(DIRECT, BLOCK, "block", "dns")) {
            throw JSONException(text("The profile has no gateway to import", "В профиле нет шлюза для импорта"))
        }
        setGateway(tag, name.ifBlank { tag }, selected.getString("type"), selected.getString("server"),
            selected.getInt("server_port"), selected.toString(), apply)
    }

    @Synchronized fun exportGateway(tag: String): Pair<String, String> {
        requireAdvanced()
        val outbound = state.getJSONObject("outbounds").getJSONObject(tag)
        val name = state.getJSONObject("names").optString(tag, tag)
        val profile = JSONObject()
            .put("log", JSONObject().put("level", "info"))
            .put("dns", JSONObject().put("strategy", "ipv4_only"))
            .put("inbounds", JSONArray().put(JSONObject().put("type", "tun").put("tag", "tun-in")
                .put("address", JSONArray().put("172.19.0.1/30")).put("auto_route", true).put("dns_mode", "hijack")))
            .put("outbounds", JSONArray().put(outbound))
            .put("route", JSONObject().put("final", tag).put("auto_detect_interface", true))
        return name to profile.toString(2)
    }

    @Synchronized fun setDefault(tag: String) = changeRules { requireRoute(tag); it.put("default", tag) }

    @Synchronized fun setOption(key: String, value: Boolean) = changeRules { it.put(key, value) }

    @Synchronized fun setApp(name: String, route: String, group: String, local: Boolean) = changeRules {
        requireRoute(route)
        it.getJSONObject("apps").put(name, JSONObject().put("route", route).put("group", group).put("local", local))
    }

    @Synchronized fun removeApp(name: String) = changeRules { it.getJSONObject("apps").remove(name) }

    @Synchronized fun setGroup(previous: String?, name: String, route: String, members: Set<String>) = changeRules { rules ->
        requireAdvanced()
        val groups = rules.getJSONObject("groups")
        require(previous == name || !groups.has(name)) { text("This group already exists", "Такая группа уже есть") }
        if (previous != null && previous != name) groups.remove(previous)
        groups.put(name, route)
        val apps = rules.getJSONObject("apps")
        keys(apps).forEach { key ->
            val app = apps.getJSONObject(key)
            if (previous != null && app.optString("group") == previous && key !in members) app.put("group", "")
        }
        members.forEach { key -> apps.ensureObject(key).put("group", name) }
    }

    @Synchronized fun removeGroup(name: String) = changeRules { rules ->
        requireAdvanced()
        rules.getJSONObject("groups").remove(name)
        val apps = rules.getJSONObject("apps")
        keys(apps).forEach { key ->
            val app = apps.getJSONObject(key)
            if (name == app.optString("group")) app.put("group", "")
        }
    }

    @Synchronized fun setGateway(tag: String?, name: String, protocol: String, host: String, port: Int,
                                 options: String, apply: (String) -> Unit, managed: ManagedServer? = null) {
        requireAdvanced()
        val next = snapshot()
        val outboundTag = tag ?: "android-${UUID.randomUUID()}"
        val outbound = JSONObject(options.ifBlank { "{}" })
            .put("tag", outboundTag).put("type", protocol).put("server", host).put("server_port", port)
        next.getJSONObject("outbounds").put(outboundTag, outbound)
        next.getJSONObject("names").put(outboundTag, name)
        if (managed != null) {
            next.ensureObject("managed_servers").put(outboundTag,
                JSONObject().put("instance", managed.instance).put("host", managed.host).put("ssh_port", managed.sshPort))
        }
        save(next, apply)
    }

    @Synchronized fun managedServer(tag: String): ManagedServer? {
        state.optJSONObject("managed_servers")?.optJSONObject(tag)?.let {
            return ManagedServer(it.getString("instance"), it.getString("host"), it.getInt("ssh_port"))
        }
        // Earlier Android installations kept the generated instance ID in the gateway tag.
        val instance = tag.removePrefix("ipfeat-")
        if (tag == instance || !serverInstance.matches(instance)) return null
        val outbound = state.getJSONObject("outbounds").optJSONObject(tag) ?: return null
        return ManagedServer(instance, outbound.getString("server"), null)
    }

    @Synchronized fun gatewayInUse(tag: String): Boolean = gatewayReferences(state, tag).isNotEmpty()

    private fun gatewayReferences(data: JSONObject, tag: String): List<Pair<JSONObject, String>> = buildList {
        val rules = data.getJSONObject("rules")
        if (rules.optString("default") == tag) add(rules to "default")
        val apps = rules.getJSONObject("apps")
        keys(apps).map { apps.getJSONObject(it) }.filter { it.optString("route") == tag }
            .forEach { add(it to "route") }
        for (key in listOf("groups", "ips")) {
            val routes = rules.getJSONObject(key)
            keys(routes).filter { routes.optString(it) == tag }.forEach { add(routes to it) }
        }
        val domains = data.getJSONObject("domains")
        keys(domains).map { domains.getJSONObject(it) }.filter { it.optString("outbound") == tag }
            .forEach { add(it to "outbound") }
    }

    @Synchronized fun removeGateway(tag: String, apply: (String) -> Unit, replacement: String? = null) {
        requireAdvanced()
        val next = snapshot()
        val references = gatewayReferences(next, tag)
        if (references.isNotEmpty()) {
            check(replacement != null && replacement != tag && replacement in routeOptions(false)) {
                text("Assign a different route to the rules using this gateway.", "Назначьте другой маршрут правилам, которые используют этот шлюз.")
            }
            references.forEach { (entry, key) -> entry.put(key, replacement) }
        }
        next.getJSONObject("outbounds").remove(tag)
        next.getJSONObject("names").remove(tag)
        next.ensureObject("managed_servers").remove(tag)
        save(next, apply)
    }

    @Synchronized fun setDomain(previous: String?, pattern: String, suffix: Boolean, route: String, apply: (String) -> Unit) {
        requireAdvanced()
        val next = snapshot()
        val name = normalizeDomain(pattern.removePrefix("*.").removePrefix("."))
        val field = if (suffix) "domain_suffix" else "domain"
        val key = "$field:$name"
        val domains = next.getJSONObject("domains")
        require(previous == key || !domains.has(key)) { text("This domain rule already exists", "Такое доменное правило уже есть") }
        if (previous != null) domains.remove(previous)
        domains.put(key, JSONObject().put("action", "route").put(field, JSONArray().put(if (suffix) ".$name" else name)).put("outbound", route))
        save(next, apply)
    }

    @Synchronized fun removeDomain(key: String, apply: (String) -> Unit) {
        requireAdvanced()
        val next = snapshot()
        next.getJSONObject("domains").remove(key)
        save(next, apply)
    }

    @Synchronized fun setIP(previous: String?, address: String, route: String) = changeRules { rules ->
        requireAdvanced()
        val octets = address.split('.')
        require(octets.size == 4 && octets.all { it.toIntOrNull() in 0..255 && it.all(Char::isDigit) }) {
            text("Enter an IPv4 address", "Введите IPv4-адрес")
        }
        val canonical = octets.joinToString(".") { it.toInt().toString() }
        val ips = rules.getJSONObject("ips")
        require(previous == canonical || !ips.has(canonical)) { text("This address already exists", "Этот адрес уже есть") }
        if (previous != null) ips.remove(previous)
        ips.put(canonical, route)
    }

    @Synchronized fun removeIP(address: String) = changeRules { requireAdvanced(); it.getJSONObject("ips").remove(address) }

    private fun normalizeDomain(pattern: String): String {
        val name = java.net.IDN.toASCII(pattern.trim().trimEnd('.'), java.net.IDN.USE_STD3_ASCII_RULES).lowercase(java.util.Locale.ROOT)
        require(name.isNotEmpty() && name.length <= 253) { text("Enter a domain name", "Введите доменное имя") }
        return name
    }

    @Synchronized fun saveChoice(identity: String, route: String) {
        require(identity.isNotEmpty())
        requireRoute(route)
        val previous = state.getJSONObject("rules").getJSONObject("apps").optJSONObject(identity)
        setApp(identity, route, previous?.optString("group").orEmpty(), previous?.optBoolean("local") == true)
    }

    private fun changeRules(edit: (JSONObject) -> Unit) {
        val next = snapshot()
        edit(next.getJSONObject("rules"))
        save(next)
    }

    private fun save(updated: JSONObject, apply: ((String) -> Unit)? = null) {
        if (apply != null) apply(configuration(updated))
        if (!prefs.edit().putString("state", updated.toString()).commit()) {
            if (apply != null) apply(configuration(state))
            error(text("Could not save ipFeat rules", "Не удалось сохранить правила ipFeat"))
        }
        state = updated
    }

    @Synchronized fun routeOptions(inherit: Boolean): Map<String, String> = buildMap {
        if (inherit && advanced()) put("", text("Group or domain rule", "По группе или доменному правилу"))
        put(DIRECT, text("Direct", "Напрямую"))
        put(BLOCK, text("No network", "Без сети"))
        if (!advanced()) return@buildMap
        val names = state.getJSONObject("names")
        keys(state.getJSONObject("outbounds")).filter { it != DIRECT }.forEach { put(it, names.optString(it, it)) }
    }

    private fun JSONObject.ensureObject(name: String): JSONObject =
        optJSONObject(name) ?: JSONObject().also { put(name, it) }

    data class ManagedServer(val instance: String, val host: String, val sshPort: Int?)

    companion object {
        private val serverInstance = Regex("[a-f0-9]{24}")
        const val DIRECT = "direct"
        const val BLOCK = "reject"
        fun keys(obj: JSONObject): List<String> = obj.keys().asSequence().toList()
        fun json(value: String): JSONObject = try {
            JSONObject(value)
        } catch (_: JSONException) {
            JSONObject()
        }
    }
}
