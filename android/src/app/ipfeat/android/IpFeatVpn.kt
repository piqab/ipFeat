package app.ipfeat.android

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.VpnService
import android.os.Build
import android.os.Process
import dagger.hilt.android.AndroidEntryPoint
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentSkipListMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import javax.inject.Inject
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.mapNotNull
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume
import kotlin.coroutines.suspendCoroutine

@AndroidEntryPoint
class IpFeatVpn : VpnService() {
    @Inject lateinit var settings: Settings
    @Inject lateinit var connectionLog: ConnectionLogStore

    @Volatile private var generation = 0L
    @Volatile private var active = false
    @Volatile private var closing = false
    private val sequence = AtomicLong()
    private val pending = ConcurrentSkipListMap<Long, RouteRequest>()
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var speedJob: Job? = null
    private var journalJob: Job? = null
    @Volatile private var journalEnabled = false
    private var notificationTraffic: NotificationTraffic? = null
    private var lastControlText: String? = null

    private data class NotificationTraffic(val app: String, val name: String, val down: Long, val up: Long)

    data class RouteRequest(val id: Long, val identity: String, val destination: String) {
        val answer = CompletableFuture<String>()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            STOP -> {
                settings.setControlEnabled(false)
                shutdown()
            }
            START, RESTORE -> if (current == null && !closing) {
                val restoring = intent.action == RESTORE
                if (restoring && (!settings.controlEnabled() || prepare(this) != null)) {
                    stopSelf(startId)
                    return START_NOT_STICKY
                }
                if (!restoring) settings.setControlEnabled(true)
                generation = generations.incrementAndGet()
                current = this
                status = ""
                createChannels()
                val text = controlText()
                startForeground(VPN_NOTIFICATION, controlNotification(text))
                lastControlText = text
                MainActivity.refreshVisible()
                if (restoring) restoreWhenNetworkReady()
                else worker.execute { establishConnection() }
            }
            else -> if (current !== this) stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun restoreWhenNetworkReady() {
        serviceScope.launch {
            try {
                val dns = awaitUnderlyingDNS()
                worker.execute { establishConnection(dns) }
            } catch (failure: kotlinx.coroutines.CancellationException) {
                throw failure
            } catch (failure: Exception) {
                startupFailed(failure)
            }
        }
    }

    private fun establishConnection(restoredDNS: String? = null) {
        try {
            if (closing) return
            val dns = underlyingDNS() ?: restoredDNS
                ?: error("У активной сети не найден IPv4-адрес DNS")
            val serviceDns = "172.19.0.2"
            val tunnel = Builder().setSession("ipFeat").setMtu(1500)
                .addAddress("172.19.0.1", 30).addRoute("0.0.0.0", 0)
                .addAddress("fdfe:dcba:9876::1", 126).addRoute("::", 0)
                .addDnsServer(serviceDns).establish()
                ?: error(settings.text("Android did not grant permission", "Android не выдал разрешение"))
            val nativeError = tunnel.use {
                if (closing) return
                Native.start(generation, it.detachFd(), settings.configuration(), dns, serviceDns, settings.connectionLogEnabled())
            }
            check(nativeError.isEmpty()) { nativeError }
            if (closing) return
            active = true
            status = ""
            mainExecutor.execute {
                if (current === this && !closing) {
                    publishControlNotification()
                    syncSpeedInShade()
                    syncConnectionLog(force = true)
                }
                MainActivity.refreshVisible()
            }
        } catch (failure: Exception) {
            startupFailed(failure)
        } catch (failure: UnsatisfiedLinkError) {
            startupFailed(failure)
        }
    }

    private fun startupFailed(failure: Throwable) {
        mainExecutor.execute {
            if (current === this && !closing) {
                status = failure.message ?: settings.text("Could not start app control", "Не удалось запустить контроль приложений")
                shutdown(showDisconnected = false)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun underlyingDNS(): String? {
        val connections = getSystemService(ConnectivityManager::class.java)
        return connections.activeNetwork?.let { ipv4Resolver(connections, it) }
            ?: connections.allNetworks.firstNotNullOfOrNull { ipv4Resolver(connections, it) }
    }

    private suspend fun awaitUnderlyingDNS(): String {
        underlyingDNS()?.let { return it }
        val connections = getSystemService(ConnectivityManager::class.java)
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        return callbackFlow {
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) { trySend(Unit) }
                override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) { trySend(Unit) }
                override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) { trySend(Unit) }
            }
            connections.registerNetworkCallback(request, callback)
            trySend(Unit)
            awaitClose { connections.unregisterNetworkCallback(callback) }
        }.mapNotNull { underlyingDNS() }.first()
    }

    private fun ipv4Resolver(connections: ConnectivityManager, network: Network): String? {
        val capabilities = connections.getNetworkCapabilities(network) ?: return null
        if (!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ||
            !capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        ) return null
        return connections.getLinkProperties(network)?.dnsServers?.firstOrNull { address ->
            address is Inet4Address && !address.isAnyLocalAddress && !address.isLoopbackAddress &&
                !address.isLinkLocalAddress && !address.isMulticastAddress &&
                address.hostAddress?.startsWith("172.19.0.") == false
        }?.hostAddress
    }

    fun findOwner(protocol: Int, source: String, destination: String): String = try {
        val uid = getSystemService(ConnectivityManager::class.java)
            .getConnectionOwnerUid(protocol, endpoint(source), endpoint(destination))
        if (uid < 0 || uid == Process.myUid()) "" else packageManager.getPackagesForUid(uid)?.singleOrNull().orEmpty()
    } catch (_: IllegalArgumentException) {
        ""
    } catch (_: SecurityException) {
        ""
    }

    private fun endpoint(value: String): InetSocketAddress {
        require(value.lastIndexOf(':') > 0) { "Invalid endpoint" }
        val host = value.substringBeforeLast(':').removeSurrounding("[", "]")
        val address = try {
            InetAddress.getByName(host)
        } catch (failure: java.net.UnknownHostException) {
            throw IllegalArgumentException("Invalid endpoint", failure)
        }
        return InetSocketAddress(address, value.substringAfterLast(':').toInt())
    }

    fun askRoute(identity: String, destination: String): String {
        if (closing || !canShowRequest()) return ""
        val request = RouteRequest(sequence.incrementAndGet(), identity, destination)
        pending[request.id] = request
        if (closing) request.answer.complete("")
        mainExecutor.execute(::refreshRequests)
        return try {
            request.answer.get(90, TimeUnit.SECONDS)
        } catch (_: Exception) {
            ""
        } finally {
            pending.remove(request.id)
            mainExecutor.execute(::refreshRequests)
        }
    }

    private fun decideRequest(request: RouteRequest, tag: String, save: Boolean) {
        if (pending[request.id] !== request) return
        if (!save || request.identity.isEmpty()) {
            request.answer.complete(tag)
            return
        }
        worker.execute {
            if (current !== this || closing || pending[request.id] !== request) return@execute
            try {
                settings.saveChoice(request.identity, tag)
                updateRules()
                request.answer.complete(tag)
            } catch (failure: Exception) {
                status = failure.message ?: settings.text("Could not save route", "Не удалось сохранить маршрут")
                request.answer.complete(Settings.BLOCK)
                MainActivity.refreshVisible()
            }
        }
    }

    private fun updateRules() {
        val nativeError = Native.update(generation, settings.rules())
        check(nativeError.isEmpty()) { nativeError }
    }

    private fun canShowRequest(): Boolean {
        if (MainActivity.isVisible()) return true
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) return false
        val channel = manager.getNotificationChannel(REQUEST_CHANNEL) ?: return false
        return manager.areNotificationsEnabled() && channel.importance != NotificationManager.IMPORTANCE_NONE
    }

    private fun refreshRequests() {
        if (!closing && pending.isNotEmpty() && canShowRequest()) {
            manager.notify(REQUEST_NOTIFICATION, Notification.Builder(this, REQUEST_CHANNEL)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setOnlyAlertOnce(true).setContentTitle(settings.text("ipFeat route request", "Запрос маршрута ipFeat"))
                .setContentText(settings.text("Pending requests: ${pending.size}", "Ожидают решения: ${pending.size}"))
                .setVisibility(Notification.VISIBILITY_PRIVATE).setContentIntent(openApp()).build())
        } else {
            manager.cancel(REQUEST_NOTIFICATION)
        }
        MainActivity.refreshVisible()
    }

    private fun openApp(): PendingIntent = PendingIntent.getActivity(
        this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    private fun controlText(): String = status.ifEmpty {
        val sample = notificationTraffic
        if (sample != null) {
            val formatter = TrafficRateFormatter(Copy(settings.english()))
            "${sample.name} · ${formatter.directions(sample.down, sample.up)}"
        } else if (active) settings.text("On", "Включён") else settings.text("Starting…", "Запуск…")
    }

    private fun publishControlNotification(force: Boolean = false) {
        if (closing || current !== this) return
        val text = controlText()
        if (!force && text == lastControlText) return
        manager.notify(VPN_NOTIFICATION, controlNotification(text))
        lastControlText = text
    }

    private fun speedInShadeAllowed(): Boolean =
        active && !closing && settings.showSpeedInShade() && manager.areNotificationsEnabled() &&
            manager.getNotificationChannel(VPN_CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE

    private fun syncSpeedInShade() {
        if (!speedInShadeAllowed()) {
            speedJob?.cancel()
            speedJob = null
            notificationTraffic = null
            publishControlNotification()
            return
        }
        if (speedJob?.isActive == true) return
        speedJob = serviceScope.launch {
            while (isActive) {
                delay(3_000)
                if (!speedInShadeAllowed()) {
                    notificationTraffic = null
                    publishControlNotification()
                    break
                }
                val previous = notificationTraffic
                notificationTraffic = withContext(Dispatchers.IO) {
                    readNotificationTraffic(previous)
                }
                publishControlNotification()
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun readNotificationTraffic(previous: NotificationTraffic?): NotificationTraffic? {
        val sample = Settings.json(Native.topTraffic(generation))
        val app = sample.optString("app")
        if (app.isEmpty()) return null
        val name = if (previous?.app == app) previous.name else try {
            packageManager.getApplicationLabel(packageManager.getApplicationInfo(app, 0)).toString()
        } catch (_: PackageManager.NameNotFoundException) {
            app
        }
        return NotificationTraffic(app, name, sample.optLong("down_bps"), sample.optLong("up_bps"))
    }

    private fun flushJournal() {
        connectionLog.append(Native.drainConnectionLog(generation))
    }

    private fun syncConnectionLog(force: Boolean = false) {
        val enabled = active && !closing && settings.connectionLogEnabled()
        if (!force && journalEnabled == enabled) return
        journalEnabled = enabled
        worker.execute {
            Native.setConnectionLog(generation, enabled)
            if (!enabled) flushJournal()
        }
        journalJob?.cancel()
        journalJob = if (enabled) serviceScope.launch {
            while (isActive) {
                delay(1_500)
                suspendCoroutine<Unit> { callback ->
                    worker.execute {
                        try {
                            if (journalEnabled) flushJournal()
                        } finally {
                            callback.resume(Unit)
                        }
                    }
                }
            }
        } else null
    }

    private fun controlNotification(text: String): Notification {
        val stop = PendingIntent.getService(this, 1, Intent(this, IpFeatVpn::class.java).setAction(STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, VPN_CHANNEL).setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentTitle(settings.text("App control", "Контроль приложений"))
            .setContentText(text).setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setOngoing(true).setContentIntent(openApp())
            .addAction(Notification.Action.Builder(null, settings.text("Turn off", "Выключить"), stop).build()).build()
    }

    private val manager get() = getSystemService(NotificationManager::class.java)

    private fun createChannels() {
        manager.createNotificationChannel(NotificationChannel(VPN_CHANNEL, settings.text("App control", "Контроль приложений"), NotificationManager.IMPORTANCE_LOW))
        manager.createNotificationChannel(NotificationChannel(REQUEST_CHANNEL, settings.text("Route requests", "Запросы маршрутов"), NotificationManager.IMPORTANCE_HIGH))
    }

    override fun onRevoke() {
        mainExecutor.execute {
            settings.setControlEnabled(false)
            shutdown()
        }
    }

    override fun onDestroy() {
        release()
        super.onDestroy()
    }

    private fun shutdown(showDisconnected: Boolean = true) {
        if (showDisconnected) status = ""
        release()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
        MainActivity.refreshVisible()
    }

    private fun release() {
        if (closing) return
        closing = true
        active = false
        serviceScope.cancel()
        journalEnabled = false
        if (current === this) current = null
        pending.values.forEach { it.answer.complete("") }
        pending.clear()
        manager.cancel(REQUEST_NOTIFICATION)
        if (generation != 0L) worker.execute {
            try {
                Native.setConnectionLog(generation, false)
                flushJournal()
            } finally {
                Native.stop(generation)
            }
        }
        MainActivity.refreshVisible()
    }

    companion object {
        const val START = "app.ipfeat.android.START"
        const val STOP = "app.ipfeat.android.STOP"
        const val CONFIGURED = "configured"
        private const val RESTORE = "app.ipfeat.android.RESTORE"
        private const val VPN_CHANNEL = "ipfeat-vpn"
        private const val REQUEST_CHANNEL = "ipfeat-requests"
        private const val VPN_NOTIFICATION = 31
        private const val REQUEST_NOTIFICATION = 32
        private val generations = AtomicLong()
        private val worker = Executors.newSingleThreadExecutor()
        @Volatile private var current: IpFeatVpn? = null
        @Volatile var status = ""
            private set

        fun forGeneration(value: Long): IpFeatVpn? = current?.takeIf { it.generation == value && !it.closing }
        fun provisioningGeneration(): Long = current?.generation ?: 0L
        fun running(): Boolean = current != null

        fun restoreControl(context: Context, settings: Settings) {
            if (!settings.controlEnabled() || running() || prepare(context) != null) return
            try {
                context.startForegroundService(Intent(context, IpFeatVpn::class.java).setAction(RESTORE))
            } catch (failure: IllegalStateException) {
                status = failure.message ?: settings.text("Could not restore app control", "Не удалось восстановить контроль приложений")
            } catch (failure: SecurityException) {
                status = failure.message ?: settings.text("Could not restore app control", "Не удалось восстановить контроль приложений")
            }
        }
        fun traffic(): String {
            val vpn = current?.takeIf { it.active && !it.closing } ?: return "[]"
            return Native.traffic(vpn.generation)
        }

        fun active(): Boolean = current?.active == true
        fun requests(): List<RouteRequest> = current?.pending?.values?.toList().orEmpty()
        fun decide(request: RouteRequest, tag: String, save: Boolean) { current?.decideRequest(request, tag, save) }

        fun refreshConnectionLog() { current?.syncConnectionLog() }

        suspend fun flushConnectionLog() = suspendCoroutine { callback ->
            val vpn = current
            if (vpn == null || !vpn.active) {
                callback.resume(Unit)
            } else {
                worker.execute {
                    try {
                        vpn.flushJournal()
                    } finally {
                        callback.resume(Unit)
                    }
                }
            }
        }

        fun refreshSpeedInShade() { current?.syncSpeedInShade() }

        fun refreshLanguage() {
            val vpn = current ?: return
            vpn.createChannels()
            vpn.publishControlNotification(force = true)
            vpn.refreshRequests()
        }

        fun applySettings(onResult: (Throwable?) -> Unit, edit: () -> Unit) {
            worker.execute {
                val failure = runCatching {
                    edit()
                    current?.takeIf { it.active && !it.closing }?.updateRules()
                }.exceptionOrNull()
                onResult(failure)
                MainActivity.refreshVisible()
            }
        }

        fun applyConfiguration(onResult: (Throwable?) -> Unit, edit: ((String) -> Unit) -> Unit) {
            worker.execute {
                val failure = runCatching {
                    edit { configuration ->
                        val vpn = current?.takeIf { it.active && !it.closing }
                        val nativeError = if (vpn == null) Native.validate(configuration)
                            else Native.reload(vpn.generation, configuration)
                        check(nativeError.isEmpty()) { nativeError }
                    }
                }.exceptionOrNull()
                onResult(failure)
                MainActivity.refreshVisible()
            }
        }
    }
}
