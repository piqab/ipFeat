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
class Settings @Inject constructor(@ApplicationContext context: Context) {
    private val prefs = context.getSharedPreferences("routing", Context.MODE_PRIVATE)
    private var state = json(prefs.getString("state", "{}") ?: "{}").apply {
        ensureObject("outbounds")
        ensureObject("names")
        ensureObject("domains")
        ensureObject("rules").apply {
            ensureObject("apps")
            ensureObject("groups")
            ensureObject("ips")
            if (!has("default")) put("default", BLOCK)
            if (!has("unknown")) put("unknown", true)
        }
    }

    @Synchronized fun snapshot(): JSONObject = JSONObject(state.toString())
    @Synchronized fun configuration(): String = configuration(state)
    @Synchronized fun rules(): String = state.getJSONObject("rules").toString()
    fun english(): Boolean = prefs.getBoolean("english", java.util.Locale.getDefault().language != "ru")
    fun setEnglish(value: Boolean) { prefs.edit().putBoolean("english", value).apply() }
    fun text(en: String, ru: String): String = if (english()) en else ru

    private fun configuration(saved: JSONObject): String = JSONObject().apply {
        for (name in listOf("outbounds", "domains")) {
            val source = saved.getJSONObject(name)
            val values = JSONArray()
            keys(source).forEach { values.put(source.get(it)) }
            put(name, values)
        }
        put("rules", saved.getJSONObject("rules"))
    }.toString()

    @Synchronized fun importProfile(name: String, text: String, apply: (String) -> Unit) {
        val profile = JSONObject(text)
        val route = profile.getJSONObject("route")
        val selected = route.getString("final")
        val outbounds = profile.getJSONArray("outbounds")
        val next = snapshot()
        val saved = next.getJSONObject("outbounds")
        val labels = next.getJSONObject("names")
        val domains = next.getJSONObject("domains")
        for (index in 0 until outbounds.length()) {
            val outbound = outbounds.getJSONObject(index)
            val tag = outbound.getString("tag")
            if (tag.isEmpty() || tag == BLOCK) throw JSONException(text("Invalid gateway tag", "Недопустимое имя шлюза"))
            saved.put(tag, outbound)
            if (tag == selected) labels.put(tag, name)
        }
        if (!saved.has(selected)) throw JSONException(text("The QR profile has no default gateway", "В QR-профиле отсутствует шлюз по умолчанию"))

        val imported = route.optJSONArray("rules") ?: JSONArray()
        for (index in 0 until imported.length()) {
            val rule = imported.getJSONObject(index)
            val action = rule.optString("action")
            if (action != "route") {
                if (action == "sniff" || action == "hijack-dns" ||
                    action == "reject" && rule.optInt("ip_version") == 6
                ) continue
                throw JSONException(text("Unsupported rule action in the QR profile", "Неподдерживаемое действие в QR-профиле"))
            }
            if (keys(rule).any { it !in setOf("action", "outbound", "domain", "domain_suffix") }) {
                throw JSONException(text("Unsupported domain rule condition", "Неподдерживаемое условие доменного правила"))
            }
            val tag = rule.getString("outbound")
            if (tag != DIRECT && !saved.has(tag)) throw JSONException(text("Missing gateway $tag for the domain", "Для домена отсутствует шлюз $tag"))
            var added = false
            for (field in listOf("domain", "domain_suffix")) {
                val patterns = rule.optJSONArray(field) ?: continue
                for (position in 0 until patterns.length()) {
                    val pattern = patterns.getString(position)
                    if (pattern.isEmpty()) throw JSONException(text("Empty domain rule", "Пустое доменное правило"))
                    val normalized = normalizeDomain(pattern.removePrefix("."))
                domains.put("$field:$normalized", JSONObject()
                        .put("action", action)
                        .put("outbound", tag)
                        .put(field, JSONArray().put(if (field == "domain_suffix") ".$normalized" else normalized)))
                    added = true
                }
            }
            if (!added) throw JSONException(text("Unsupported rule in the QR profile", "Неподдерживаемое правило в QR-профиле"))
        }
        save(next, apply)
    }

    @Synchronized fun setDefault(tag: String) = changeRules { it.put("default", tag) }

    @Synchronized fun setOption(key: String, value: Boolean) = changeRules { it.put(key, value) }

    @Synchronized fun setApp(name: String, route: String, group: String, local: Boolean) = changeRules {
        it.getJSONObject("apps").put(name, JSONObject().put("route", route).put("group", group).put("local", local))
    }

    @Synchronized fun removeApp(name: String) = changeRules { it.getJSONObject("apps").remove(name) }

    @Synchronized fun setGroup(previous: String?, name: String, route: String, members: Set<String>) = changeRules { rules ->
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
        rules.getJSONObject("groups").remove(name)
        val apps = rules.getJSONObject("apps")
        keys(apps).forEach { key ->
            val app = apps.getJSONObject(key)
            if (name == app.optString("group")) app.put("group", "")
        }
    }

    @Synchronized fun setGateway(tag: String?, name: String, protocol: String, host: String, port: Int,
                                 options: String, apply: (String) -> Unit) {
        val next = snapshot()
        val outboundTag = tag ?: "android-${UUID.randomUUID()}"
        val outbound = JSONObject(options.ifBlank { "{}" })
            .put("tag", outboundTag).put("type", protocol).put("server", host).put("server_port", port)
        next.getJSONObject("outbounds").put(outboundTag, outbound)
        next.getJSONObject("names").put(outboundTag, name)
        save(next, apply)
    }

    @Synchronized fun removeGateway(tag: String, apply: (String) -> Unit) {
        val next = snapshot()
        val rules = next.getJSONObject("rules")
        val used = rules.optString("default") == tag ||
            keys(rules.getJSONObject("apps")).any { rules.getJSONObject("apps").getJSONObject(it).optString("route") == tag } ||
            listOf("groups", "ips").any { key ->
                val routes = rules.getJSONObject(key)
                keys(routes).any { routes.optString(it) == tag }
            } || keys(next.getJSONObject("domains")).any { next.getJSONObject("domains").getJSONObject(it).optString("outbound") == tag }
        check(!used) { text("Assign a different route to the rules using this gateway.", "Назначьте другой маршрут правилам, которые используют этот шлюз.") }
        next.getJSONObject("outbounds").remove(tag)
        next.getJSONObject("names").remove(tag)
        save(next, apply)
    }

    @Synchronized fun setDomain(previous: String?, pattern: String, suffix: Boolean, route: String, apply: (String) -> Unit) {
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
        val next = snapshot()
        next.getJSONObject("domains").remove(key)
        save(next, apply)
    }

    @Synchronized fun setIP(previous: String?, address: String, route: String) = changeRules { rules ->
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

    @Synchronized fun removeIP(address: String) = changeRules { it.getJSONObject("ips").remove(address) }

    private fun normalizeDomain(pattern: String): String {
        val name = java.net.IDN.toASCII(pattern.trim().trimEnd('.'), java.net.IDN.USE_STD3_ASCII_RULES).lowercase(java.util.Locale.ROOT)
        require(name.isNotEmpty() && name.length <= 253) { text("Enter a domain name", "Введите доменное имя") }
        return name
    }

    @Synchronized fun saveChoice(identity: String, destination: String, route: String) {
        if (identity.isEmpty()) {
            changeRules { it.getJSONObject("ips").put(destination.substringBeforeLast(':'), route) }
        } else {
            val previous = state.getJSONObject("rules").getJSONObject("apps").optJSONObject(identity)
            setApp(identity, route, previous?.optString("group").orEmpty(), previous?.optBoolean("local") == true)
        }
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
        if (inherit) put("", text("Group or domain rule", "По группе или доменному правилу"))
        put(DIRECT, text("Direct", "Напрямую"))
        put(BLOCK, text("No network", "Без сети"))
        val names = state.getJSONObject("names")
        keys(state.getJSONObject("outbounds")).filter { it != DIRECT }.forEach { put(it, names.optString(it, it)) }
    }

    private fun JSONObject.ensureObject(name: String): JSONObject =
        optJSONObject(name) ?: JSONObject().also { put(name, it) }

    companion object {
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
