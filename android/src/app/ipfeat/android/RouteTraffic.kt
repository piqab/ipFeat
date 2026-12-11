package app.ipfeat.android

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import java.text.NumberFormat
import java.util.Locale

internal data class RouteTraffic(
    val app: String,
    val route: String,
    val reason: String,
    val status: String,
    val down: Long,
    val up: Long,
)

@Composable
internal fun rememberRouteTraffic(enabled: Boolean): State<Map<String, List<RouteTraffic>>> {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val traffic = remember { mutableStateOf<Map<String, List<RouteTraffic>>>(emptyMap()) }
    LaunchedEffect(lifecycle, enabled) {
        traffic.value = emptyMap()
        if (!enabled) return@LaunchedEffect
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            while (isActive) {
                traffic.value = withContext(Dispatchers.IO) {
                    val rows = JSONArray(IpFeatVpn.traffic())
                    (0 until rows.length()).map { index ->
                        val row = rows.getJSONObject(index)
                        RouteTraffic(row.getString("app"), row.getString("route"), row.getString("reason"),
                            row.getString("status"), row.getLong("down_bps"), row.getLong("up_bps"))
                    }.sortedWith(compareByDescending<RouteTraffic> { it.down + it.up }
                        .thenBy { it.route }.thenBy { it.reason }).groupBy { it.app }
                }
                delay(1000)
            }
        }
    }
    return traffic
}

internal class TrafficRateFormatter(private val copy: Copy) {
    private val number = NumberFormat.getNumberInstance(Locale.forLanguageTag(copy("en", "ru")))
        .apply { maximumFractionDigits = 1 }

    fun directions(down: Long, up: Long): String = "↓ ${speed(down)}   ↑ ${speed(up)}"

    private fun speed(bps: Long): String = when {
        bps >= 1_000_000 -> "${number.format(bps / 1_000_000.0)} ${copy("Mbps", "Мбит/с")}"
        bps >= 1_000 -> "${number.format(bps / 1_000.0)} ${copy("Kbps", "Кбит/с")}"
        bps == 0L -> "0 ${copy("Kbps", "Кбит/с")}"
        else -> "${number.format(bps)} ${copy("bps", "бит/с")}"
    }
}

@Composable
internal fun RouteTrafficDetails(copy: Copy, samples: List<RouteTraffic>, routes: Map<String, String>, controlActive: Boolean) {
    val rate = remember(copy("en", "ru")) { TrafficRateFormatter(copy) }
    val style = MaterialTheme.typography.bodySmall
    val subdued = MaterialTheme.colorScheme.onSurfaceVariant
    if (samples.isEmpty()) {
        val status = if (controlActive) copy("No active connections", "Нет активных соединений")
            else copy("App control is off", "Контроль приложений выключен")
        Text(status, style = style, color = subdued)
        Text(rate.directions(0, 0), style = style, color = subdued)
        return
    }
    samples.forEach { entry ->
        val route = when (entry.route) {
            "system_dns" -> copy("System DNS · Direct", "Системный DNS · Напрямую")
            else -> routes[entry.route] ?: entry.route
        }
        val reason = routeReason(copy, entry.reason)
        val status = when (entry.status) {
            "connecting" -> copy("Connecting", "Подключение")
            "blocked" -> copy("Blocked", "Заблокировано")
            "failed" -> copy("Connection error", "Ошибка соединения")
            "idle" -> copy("Closed", "Закрыто")
            else -> ""
        }
        val label = if (entry.status == "active") copy("Actual", "Фактически")
            else copy("Route", "Маршрут")
        Text(listOf("$label · $route", reason, status).filter { it.isNotEmpty() }.joinToString(" · "),
            style = style, color = if (entry.status == "failed") MaterialTheme.colorScheme.error else subdued)
        Text(rate.directions(entry.down, entry.up), style = style, color = subdued)
    }
}

internal fun routeReason(copy: Copy, reason: String): String = when (reason) {
        "app" -> copy("app rule", "правило приложения")
        "group" -> copy("group rule", "правило группы")
        "ip" -> copy("IP rule", "правило IP")
        "local" -> copy("local network", "локальная сеть")
        "domain" -> copy("domain rule", "доменное правило")
        "default" -> copy("default route", "маршрут по умолчанию")
        "request" -> copy("route request", "выбор в запросе")
        "no_rule" -> copy("no matching rule", "нет подходящего правила")
        "unavailable" -> copy("route unavailable", "маршрут недоступен")
        "no_answer" -> copy("request unanswered", "запрос без ответа")
    "unsupported_protocol" -> copy("unsupported protocol", "протокол не поддерживается")
    "unsupported_ipv6" -> copy("IPv6 is blocked", "IPv6 заблокирован")
        else -> ""
    }
