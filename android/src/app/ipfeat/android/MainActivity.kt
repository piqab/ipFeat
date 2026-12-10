package app.ipfeat.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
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

    private var revision by mutableStateOf(0)
    private val notifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) { prepareControl() }
    private val consent = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode == RESULT_OK) startControl()
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        enableEdgeToEdge()
        setContent {
            IpFeatScreen(
                revision = revision,
                settings = settings,
                onLanguage = {
                    settings.setEnglish(!settings.english())
                    revision++
                    IpFeatVpn.refreshLanguage()
                },
                onToggle = ::toggleControl,
            )
        }
    }

    override fun onResume() {
        super.onResume()
        visible = this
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
