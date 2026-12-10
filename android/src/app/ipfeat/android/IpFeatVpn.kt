package app.ipfeat.android

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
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

@AndroidEntryPoint
class IpFeatVpn : VpnService() {
    @Inject lateinit var settings: Settings

    @Volatile private var generation = 0L
    @Volatile private var active = false
    @Volatile private var closing = false
    private val sequence = AtomicLong()
    private val pending = ConcurrentSkipListMap<Long, RouteRequest>()

    data class RouteRequest(val id: Long, val identity: String, val destination: String) {
        val answer = CompletableFuture<String>()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            STOP -> shutdown()
            START -> if (current == null) {
                generation = generations.incrementAndGet()
                current = this
                status = ""
                createChannels()
                startForeground(VPN_NOTIFICATION, controlNotification())
                MainActivity.refreshVisible()
                worker.execute(::establishConnection)
            }
            else -> if (current !== this) stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun establishConnection() {
        try {
            val dns = underlyingDNS()
            if (closing) return
            val tunnel = Builder().setSession("ipFeat").setMtu(1500)
                .addAddress("172.19.0.1", 30).addRoute("0.0.0.0", 0)
                .addAddress("fdfe:dcba:9876::1", 126).addRoute("::", 0)
                .addDnsServer("172.19.0.2").establish()
                ?: error(settings.text("Android did not grant permission", "Android не выдал разрешение"))
            val nativeError = tunnel.use {
                if (closing) return
                Native.start(generation, it.detachFd(), settings.configuration(), dns)
            }
            check(nativeError.isEmpty()) { nativeError }
            if (closing) return
            active = true
            status = ""
            mainExecutor.execute {
                if (current === this && !closing) manager.notify(VPN_NOTIFICATION, controlNotification())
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
    private fun underlyingDNS(): String {
        val connections = getSystemService(ConnectivityManager::class.java)
        return connections.activeNetwork?.let { ipv4Resolver(connections, it) }
            ?: connections.allNetworks.firstNotNullOfOrNull { ipv4Resolver(connections, it) }
            ?: error("У активной сети не найден IPv4-адрес DNS")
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
        if (!save) {
            request.answer.complete(tag)
            return
        }
        worker.execute {
            if (current !== this || closing || pending[request.id] !== request) return@execute
            try {
                settings.saveChoice(request.identity, request.destination, tag)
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

    private fun controlNotification(): Notification {
        val stop = PendingIntent.getService(this, 1, Intent(this, IpFeatVpn::class.java).setAction(STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, VPN_CHANNEL).setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentTitle(settings.text("App control", "Контроль приложений"))
            .setContentText(status.ifEmpty { if (active) settings.text("On", "Включён") else settings.text("Starting…", "Запуск…") })
            .setOngoing(true).setContentIntent(openApp())
            .addAction(Notification.Action.Builder(null, settings.text("Turn off", "Выключить"), stop).build()).build()
    }

    private val manager get() = getSystemService(NotificationManager::class.java)

    private fun createChannels() {
        manager.createNotificationChannel(NotificationChannel(VPN_CHANNEL, settings.text("App control", "Контроль приложений"), NotificationManager.IMPORTANCE_LOW))
        manager.createNotificationChannel(NotificationChannel(REQUEST_CHANNEL, settings.text("Route requests", "Запросы маршрутов"), NotificationManager.IMPORTANCE_HIGH))
    }

    override fun onRevoke() { mainExecutor.execute { shutdown() } }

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
        if (current === this) current = null
        pending.values.forEach { it.answer.complete("") }
        pending.clear()
        manager.cancel(REQUEST_NOTIFICATION)
        if (generation != 0L) worker.execute { Native.stop(generation) }
        MainActivity.refreshVisible()
    }

    companion object {
        const val START = "app.ipfeat.android.START"
        const val STOP = "app.ipfeat.android.STOP"
        const val CONFIGURED = "configured"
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
        fun running(): Boolean = current != null
        fun active(): Boolean = current?.active == true
        fun requests(): List<RouteRequest> = current?.pending?.values?.toList().orEmpty()
        fun decide(request: RouteRequest, tag: String, save: Boolean) { current?.decideRequest(request, tag, save) }

        fun refreshLanguage() {
            val vpn = current ?: return
            vpn.createChannels()
            vpn.manager.notify(VPN_NOTIFICATION, vpn.controlNotification())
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
