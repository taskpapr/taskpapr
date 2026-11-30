package com.taskpapr.app

import android.app.Activity
import android.app.Application
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon
import android.os.Bundle
import com.google.androidbrowserhelper.trusted.LauncherActivity
import com.taskpapr.app.widget.Connection
import com.taskpapr.app.widget.Refresher
import com.taskpapr.app.widget.SetupActivity

/**
 * App-wide hooks for the home-screen widget:
 *
 * - opening the app refreshes the widget. The web app itself runs in Chrome
 *   (a Trusted Web Activity), so the launch is the only moment this app sees;
 *   changes made in the web app after that are picked up by the widget's
 *   periodic refresh, its footer ("tap to refresh") or its own actions.
 * - the app icon's long-press menu gets a "Widget settings" entry, the way to
 *   reach the widget's setup screen once the widget is connected.
 */
class TaskpaprApp : Application() {
    override fun onCreate() {
        super.onCreate()

        getSystemService(ShortcutManager::class.java)?.let { sm ->
            val shortcut = ShortcutInfo.Builder(this, "widget-settings")
                .setShortLabel("Widget settings")
                .setLongLabel("Home-screen widget settings")
                .setIcon(Icon.createWithResource(this, R.mipmap.ic_launcher))
                .setIntent(Intent(Intent.ACTION_MAIN).setClass(this, SetupActivity::class.java))
                .build()
            runCatching { sm.dynamicShortcuts = listOf(shortcut) }
        }

        registerActivityLifecycleCallbacks(object : ActivityLifecycleCallbacks {
            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {
                if (activity is LauncherActivity && Connection.isConnected(activity)) {
                    Refresher.enqueueNow(activity)
                }
            }
            override fun onActivityStarted(activity: Activity) {}
            override fun onActivityResumed(activity: Activity) {}
            override fun onActivityPaused(activity: Activity) {}
            override fun onActivityStopped(activity: Activity) {}
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
            override fun onActivityDestroyed(activity: Activity) {}
        })
    }
}
