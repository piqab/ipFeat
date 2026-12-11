package app.ipfeat.android

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import dagger.hilt.android.AndroidEntryPoint
import javax.inject.Inject

@AndroidEntryPoint
class ControlBootReceiver : BroadcastReceiver() {
    @Inject lateinit var settings: Settings

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED) IpFeatVpn.restoreControl(context, settings)
    }
}
