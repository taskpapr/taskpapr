package com.taskpapr.app.widget

import android.app.Activity
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.graphics.Color
import android.os.Bundle
import android.text.InputType
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.view.WindowInsets
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.taskpapr.app.R
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * The widget's one-time setup: paste an API key, check it against the
 * server, and optionally put the widget on the home screen. Reached from the
 * widget ("Connect taskpapr" / "Reconnect needed") and from the app icon's
 * long-press menu ("Widget settings").
 *
 * The rest of the app is the web app in Chrome, so this is the only native
 * screen. Plain platform views: no UI toolkit dependency for one form.
 */
class SetupActivity : Activity() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    private lateinit var status: TextView
    private lateinit var keyField: EditText
    private lateinit var originField: EditText
    private lateinit var connect: Button
    private lateinit var addWidget: Button
    private lateinit var disconnect: Button

    private val allowOrigin by lazy { resources.getBoolean(R.bool.allow_origin_override) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        title = "taskpapr widget"

        // Debug builds only (test/android.sh): start pointed at the test
        // host's throwaway server. Only localhost origins are taken from an
        // intent, so another app can't redirect the widget's key elsewhere.
        if (allowOrigin) {
            intent.getStringExtra("origin")?.takeIf(Connection::isLocalTestOrigin)
                ?.let { Connection.setOriginOverride(this, it) }
        }

        val pad = dp(20)
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, pad, pad, pad)
        }
        column.addView(text("taskpapr widget", 22f, bold = true))
        column.addView(text(
            "The widget shows your Today list on the home screen. It signs in with an API key: " +
                "create one in taskpapr under Settings → API keys, copy it, and paste it here. " +
                "You only need to do this once.",
            15f,
        ).apply { setPadding(0, dp(8), 0, dp(8)) })
        column.addView(button("Open taskpapr Settings") {
            startActivity(openAppIntent(this, "/settings"))
        })

        originField = EditText(this).apply {
            hint = "Server origin (debug builds only)"
            setText(Connection.origin(this@SetupActivity))
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
            visibility = if (allowOrigin) View.VISIBLE else View.GONE
        }
        column.addView(originField)

        keyField = EditText(this).apply {
            hint = "Paste your API key (tp_…)"
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD or
                InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            isSingleLine = true
            // Password input types default to a monospace font, hint included.
            typeface = android.graphics.Typeface.DEFAULT
        }
        column.addView(keyField)

        connect = button("Connect") { connect() }
        column.addView(connect)

        status = text("", 15f).apply { setPadding(0, dp(12), 0, dp(12)) }
        column.addView(status)

        addWidget = button("Add widget to home screen") { pinWidget() }
        column.addView(addWidget)
        disconnect = button("Disconnect") { disconnect() }
        column.addView(disconnect)

        val root = ScrollView(this).apply {
            setBackgroundColor(Color.parseColor("#F5F0E8"))
            addView(column, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
            // Edge-to-edge (targetSdk 35+): keep the form clear of the
            // status and navigation bars and the keyboard.
            setOnApplyWindowInsetsListener { v, insets ->
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
                v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                insets
            }
        }
        setContentView(root)
        render()
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }

    private fun render(message: String? = null) {
        val connected = Connection.isConnected(this)
        status.text = message ?: if (connected) {
            "Connected to ${Connection.origin(this)}. To use a different key, paste it above."
        } else {
            "Not connected."
        }
        addWidget.visibility =
            if (connected && getSystemService(AppWidgetManager::class.java).isRequestPinAppWidgetSupported) View.VISIBLE else View.GONE
        disconnect.visibility = if (connected) View.VISIBLE else View.GONE
    }

    private fun connect() {
        val key = keyField.text.toString().trim()
        if (!key.startsWith("tp_") || key.length < 10) {
            render("That doesn’t look like a taskpapr API key: keys start with tp_.")
            return
        }
        // Debug builds: the typed origin is only saved once the key is
        // verified against it, so a failed attempt can't repoint a working
        // connection.
        val origin = if (allowOrigin) originField.text.toString().trim().trimEnd('/') else Connection.origin(this)
        connect.isEnabled = false
        getSystemService(android.view.inputmethod.InputMethodManager::class.java)
            ?.hideSoftInputFromWindow(keyField.windowToken, 0)
        render("Checking the key with $origin…")
        scope.launch {
            val result = Api(origin, key).me()
            connect.isEnabled = true
            when (result) {
                is ApiResult.Ok -> {
                    if (allowOrigin) Connection.setOriginOverride(this@SetupActivity, origin)
                    Connection.setApiKey(this@SetupActivity, key)
                    keyField.text.clear()
                    render("Connected as ${result.value}.")
                    // Never show another account's list. Not cancellable: it
                    // must finish even if this screen closes. The first fetch
                    // runs in WorkManager for the same reason.
                    withContext(NonCancellable) { Refresher.reset(this@SetupActivity) }
                    Refresher.schedulePeriodic(this@SetupActivity)
                    Refresher.enqueueNow(this@SetupActivity)
                }
                ApiResult.Unauthorized -> render("taskpapr didn’t accept that key. Check you copied all of it, or create a new one.")
                ApiResult.SubscriptionRequired -> render("That key works, but the account’s trial or subscription has ended.")
                is ApiResult.Failed -> render("Couldn’t check the key: ${result.reason}.")
            }
        }
    }

    private fun pinWidget() {
        val ok = getSystemService(AppWidgetManager::class.java)
            .requestPinAppWidget(ComponentName(this, TodayWidgetReceiver::class.java), null, null)
        if (!ok) render("Your launcher can’t add widgets from here. Long-press the home screen and choose Widgets instead.")
    }

    private fun disconnect() {
        Connection.clearApiKey(this)
        Refresher.cancelPeriodic(this)
        scope.launch { withContext(NonCancellable) { Refresher.reset(this@SetupActivity) } }
        render("Disconnected. The widget will ask to be connected again.")
    }

    private fun text(s: String, sizeSp: Float, bold: Boolean = false) = TextView(this).apply {
        text = s
        setTextColor(Color.parseColor("#2B2A28"))
        setTextSize(TypedValue.COMPLEX_UNIT_SP, sizeSp)
        if (bold) setTypeface(typeface, android.graphics.Typeface.BOLD)
        gravity = Gravity.START
    }

    private fun button(label: String, onClick: () -> Unit) = Button(this).apply {
        text = label
        isAllCaps = false
        setOnClickListener { onClick() }
    }

    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
}
