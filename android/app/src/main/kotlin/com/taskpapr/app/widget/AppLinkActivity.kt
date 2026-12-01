package com.taskpapr.app.widget

import android.content.Context
import android.content.Intent
import android.net.Uri
import com.google.androidbrowserhelper.trusted.LauncherActivity

/**
 * Opens the taskpapr web app (the Trusted Web Activity) at a path on this
 * app's own server: "/" from the widget's header and task titles,
 * "/?capture=1" from its + button, "/settings" from the setup screen.
 *
 * The app icon's LauncherActivity only takes https URLs from intents, so it
 * can't open a debug build's http://localhost test server. This subclass is
 * not exported, so only this app can start it, and it only ever opens a path
 * on [Connection.origin]: it can't be pointed at another site.
 */
class AppLinkActivity : LauncherActivity() {
    override fun getLaunchingUrl(): Uri {
        val path = intent?.getStringExtra(EXTRA_PATH)?.takeIf { it.startsWith("/") && !it.startsWith("//") } ?: "/"
        return Uri.parse(Connection.origin(this) + path)
    }

    companion object {
        private const val EXTRA_PATH = "com.taskpapr.app.PATH"

        fun intent(context: Context, path: String): Intent =
            Intent(context, AppLinkActivity::class.java)
                .putExtra(EXTRA_PATH, path)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    }
}
