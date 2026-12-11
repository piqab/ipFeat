package app.ipfeat.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import dagger.hilt.android.AndroidEntryPoint
import javax.inject.Inject

@AndroidEntryPoint
class MainActivity : ComponentActivity() {
    @Inject lateinit var settings: Settings
    @Inject lateinit var connectionLog: ConnectionLogStore
    @Inject lateinit var activation: AndroidActivation

    private var restoredControl = false
    private var revision by mutableStateOf(0)
    private val notifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) { prepareControl() }
    private val consent = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode == RESULT_OK) startControl()
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        updateSystemBars(settings.forceLightTheme())
        setContent {
            IpFeatScreen(
                revision = revision,
                settings = settings,
                connectionLog = connectionLog,
                activation = activation,
                onLanguage = {
                    settings.setEnglish(!settings.english())
                    revision++
                    IpFeatVpn.refreshLanguage()
                },
                onToggleLightTheme = {
                    val light = !settings.forceLightTheme()
                    settings.setForceLightTheme(light)
                    updateSystemBars(light)
                    revision++
                },
                onToggle = ::toggleControl,
                onConnectionLog = { enabled ->
                    settings.setConnectionLogEnabled(enabled)
                    IpFeatVpn.refreshConnectionLog()
                    revision++
                },
                onSpeedInShade = { enabled ->
                    settings.setShowSpeedInShade(enabled)
                    IpFeatVpn.refreshSpeedInShade()
                    revision++
                },
            )
        }
    }

    private fun updateSystemBars(light: Boolean) {
        if (light) {
            val style = SystemBarStyle.light(Color.TRANSPARENT, Color.TRANSPARENT)
            enableEdgeToEdge(statusBarStyle = style, navigationBarStyle = style)
        } else {
            enableEdgeToEdge()
        }
    }

    override fun onResume() {
        super.onResume()
        visible = this
        if (!restoredControl) {
            restoredControl = true
            IpFeatVpn.restoreControl(this, settings)
        }
        IpFeatVpn.refreshSpeedInShade()
        revision++
    }

    override fun onPause() {
        if (visible === this) visible = null
        super.onPause()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        revision++
    }

    private fun toggleControl() {
        if (IpFeatVpn.running()) {
            startService(Intent(this, IpFeatVpn::class.java).setAction(IpFeatVpn.STOP))
        } else if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            prepareControl()
        }
    }

    private fun prepareControl() {
        val intent = VpnService.prepare(this)
        if (intent == null) startControl() else consent.launch(intent)
    }

    private fun startControl() {
        startForegroundService(Intent(this, IpFeatVpn::class.java).setAction(IpFeatVpn.START))
    }

    companion object {
        @Volatile private var visible: MainActivity? = null

        fun isVisible(): Boolean = visible != null

        fun refreshVisible() {
            val activity = visible ?: return
            activity.runOnUiThread {
                if (visible === activity && !activity.isFinishing) activity.revision++
            }
        }
    }
}
