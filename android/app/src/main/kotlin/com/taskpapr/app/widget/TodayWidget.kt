package com.taskpapr.app.widget

import android.content.Context
import android.content.Intent
import android.text.format.DateFormat
import android.text.format.DateUtils
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.action.Action
import androidx.glance.action.ActionParameters
import androidx.glance.action.actionParametersOf
import androidx.glance.action.clickable
import androidx.glance.appwidget.CheckBox
import androidx.glance.appwidget.CheckboxDefaults
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import androidx.glance.appwidget.SizeMode
import androidx.glance.appwidget.action.ActionCallback
import androidx.glance.appwidget.action.actionRunCallback
import androidx.glance.appwidget.action.actionStartActivity
import androidx.glance.appwidget.cornerRadius
import androidx.glance.appwidget.lazy.LazyColumn
import androidx.glance.appwidget.lazy.items
import androidx.glance.appwidget.provideContent
import androidx.glance.background
import androidx.glance.currentState
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.ColumnScope
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.semantics.contentDescription
import androidx.glance.semantics.semantics
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextStyle
import androidx.glance.unit.ColorProvider
import androidx.datastore.preferences.core.Preferences
import java.util.Calendar
import java.util.Locale

// The web app's palette (public/style.css, manifest theme colour).
private val Paper = ColorProvider(Color(0xFFF5F0E8))
private val Ink = ColorProvider(Color(0xFF2B2A28))
private val Muted = ColorProvider(Color(0xFF8A857C))
private val Rule = ColorProvider(Color(0xFFE4DDD0))
private val Accent = ColorProvider(Color(0xFF2C5F8A))
private val Warn = ColorProvider(Color(0xFFA24A3A))

/**
 * The Today widget: Today's not-done tasks with a tick each, a + that opens
 * quick capture, and a footer that says when the list was fetched.
 *
 * Calm by default (tenet 6): no animation, no badges, no counts in red.
 * Errors are one quiet line; a rejected key replaces the list with a
 * reconnect message rather than showing someone a list that may be stale.
 */
class TodayWidget : GlanceAppWidget() {
    override val sizeMode = SizeMode.Single

    override suspend fun provideGlance(context: Context, id: GlanceId) {
        provideContent {
            // Reading the revision ties recomposition to Refresher.redraw().
            currentState<Preferences>()[Refresher.REVISION]
            Content(context, WidgetData.load(context))
        }
    }
}

class TodayWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget = TodayWidget()

    override fun onEnabled(context: Context) {
        super.onEnabled(context)
        Refresher.schedulePeriodic(context)
    }

    override fun onUpdate(
        context: Context,
        appWidgetManager: android.appwidget.AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        super.onUpdate(context, appWidgetManager, appWidgetIds)
        // A widget was added (or the launcher asked for a redraw): make sure
        // the periodic refresh exists and fetch fresh data now.
        if (Connection.isConnected(context)) {
            Refresher.schedulePeriodic(context)
            Refresher.enqueueNow(context)
        }
    }

    override fun onDisabled(context: Context) {
        super.onDisabled(context)
        Refresher.cancelPeriodic(context)
    }
}

internal val TaskIdKey = ActionParameters.Key<Long>("taskId")

/** The tick next to a task. */
class CompleteTaskAction : ActionCallback {
    override suspend fun onAction(context: Context, glanceId: GlanceId, parameters: ActionParameters) {
        val id = parameters[TaskIdKey] ?: return
        Refresher.complete(context, id)
    }
}

/** The footer: refresh now. */
class RefreshAction : ActionCallback {
    override suspend fun onAction(context: Context, glanceId: GlanceId, parameters: ActionParameters) {
        Refresher.refresh(context)
    }
}

/** Opens the taskpapr app (the Trusted Web Activity) at [path]. */
fun openAppIntent(context: Context, path: String): Intent = AppLinkActivity.intent(context, path)

private fun openSetup(context: Context): Action =
    actionStartActivity(Intent(context, SetupActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))

@Composable
private fun Content(context: Context, data: WidgetData) {
    Column(
        modifier = GlanceModifier.fillMaxSize().background(Paper).cornerRadius(16.dp).padding(12.dp),
    ) {
        when (data.status) {
            WidgetData.Status.NOT_CONNECTED -> Message(
                title = "Connect taskpapr",
                body = "Tap to add your API key and show Today here.",
                onClick = openSetup(context),
            )
            WidgetData.Status.UNAUTHORIZED -> Message(
                title = "Reconnect needed",
                body = "taskpapr no longer accepts this widget’s API key. Tap to reconnect.",
                onClick = openSetup(context),
            )
            WidgetData.Status.SUBSCRIPTION_REQUIRED -> Message(
                title = "Subscription ended",
                body = "Your taskpapr trial or subscription has ended. Tap to open taskpapr.",
                onClick = actionStartActivity(openAppIntent(context, "/")),
            )
            WidgetData.Status.OK, WidgetData.Status.ERROR -> TodayList(context, data)
        }
    }
}

@Composable
private fun Message(title: String, body: String, onClick: Action) {
    Column(modifier = GlanceModifier.fillMaxSize().clickable(onClick)) {
        Text(title, style = TextStyle(color = Ink, fontSize = 16.sp, fontWeight = FontWeight.Bold))
        Spacer(GlanceModifier.height(4.dp))
        Text(body, style = TextStyle(color = Muted, fontSize = 13.sp))
    }
}

@Composable
private fun ColumnScope.TodayList(context: Context, data: WidgetData) {
    val tasks = data.tasks
    // Ticks being sent are no longer counted: the header agrees with what
    // the user just did (and goes back up if a completion fails).
    val openCount = tasks.count { it.id !in data.pending }
    // Header: "Today" (opens the app) and + (opens quick capture).
    Row(modifier = GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(
            text = if (data.fetchedAt == 0L) "Today" else "Today ($openCount)",
            style = TextStyle(color = Ink, fontSize = 16.sp, fontWeight = FontWeight.Bold),
            modifier = GlanceModifier.defaultWeight()
                .clickable(actionStartActivity(openAppIntent(context, "/")))
                .semantics { contentDescription = "Open taskpapr" },
        )
        Text(
            text = "+",
            style = TextStyle(color = Accent, fontSize = 22.sp, fontWeight = FontWeight.Bold),
            modifier = GlanceModifier.padding(horizontal = 10.dp)
                .clickable(actionStartActivity(openAppIntent(context, "/?capture=1")))
                .semantics { contentDescription = "Add task" },
        )
    }
    Spacer(GlanceModifier.height(6.dp))

    Box(modifier = GlanceModifier.defaultWeight().fillMaxWidth()) {
        when {
            data.fetchedAt == 0L && data.status == WidgetData.Status.OK ->
                Text("Loading…", style = TextStyle(color = Muted, fontSize = 13.sp))
            data.fetchedAt == 0L ->
                Text("Nothing loaded yet.", style = TextStyle(color = Muted, fontSize = 13.sp))
            tasks.isEmpty() ->
                Text("Nothing in Today.", style = TextStyle(color = Muted, fontSize = 13.sp))
            else -> LazyColumn {
                items(tasks, itemId = { it.id }) { task -> TaskRow(context, task, task.id in data.pending) }
            }
        }
    }

    Footer(context, data)
}

@Composable
private fun TaskRow(context: Context, task: TodayTask, pending: Boolean) {
    Column {
        Row(
            modifier = GlanceModifier.fillMaxWidth().padding(vertical = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            CheckBox(
                checked = pending,
                onCheckedChange = if (pending) null else actionRunCallback<CompleteTaskAction>(
                    actionParametersOf(TaskIdKey to task.id),
                ),
                colors = CheckboxDefaults.colors(checkedColor = Accent, uncheckedColor = Muted),
                modifier = GlanceModifier.semantics { contentDescription = "Complete ${task.title}" },
            )
            Text(
                text = task.title,
                maxLines = 2,
                style = TextStyle(color = if (pending) Muted else Ink, fontSize = 14.sp),
                modifier = GlanceModifier.defaultWeight()
                    .clickable(actionStartActivity(openAppIntent(context, "/"))),
            )
        }
        Spacer(GlanceModifier.fillMaxWidth().height(1.dp).background(Rule))
    }
}

@Composable
private fun Footer(context: Context, data: WidgetData) {
    // Absolute time, not "N min ago": the widget only redraws when it
    // refreshes, so a relative age would silently go wrong between redraws.
    // An absolute time is true for as long as it's on screen (tenet 15).
    val (text, color) = when {
        data.status == WidgetData.Status.ERROR && data.fetchedAt > 0 ->
            "Couldn’t refresh (${data.error}). Showing ${describeTime(context, data.fetchedAt)} · tap to retry" to Warn
        data.status == WidgetData.Status.ERROR ->
            "Couldn’t load Today (${data.error}) · tap to retry" to Warn
        data.fetchedAt > 0 -> "Updated ${describeTime(context, data.fetchedAt)}" to Muted
        else -> "Not loaded yet \u00b7 tap to refresh" to Muted
    }
    Spacer(GlanceModifier.height(6.dp))
    Text(
        text = text,
        maxLines = 2,
        style = TextStyle(color = color, fontSize = 11.sp),
        modifier = GlanceModifier.fillMaxWidth().clickable(actionRunCallback<RefreshAction>()),
    )
}

/** "14:05" today, "Mon 14:05" within the week, "23 Nov 14:05" before that. */
internal fun describeTime(context: Context, millis: Long): String {
    val now = Calendar.getInstance()
    val then = Calendar.getInstance().apply { timeInMillis = millis }
    val time = DateFormat.getTimeFormat(context).format(then.time)
    if (DateUtils.isToday(millis)) return time
    val skeleton = if (now.timeInMillis - millis < 6 * DateUtils.DAY_IN_MILLIS) "EEE" else "dMMM"
    val day = DateFormat.format(DateFormat.getBestDateTimePattern(Locale.getDefault(), skeleton), then)
    return "$day $time"
}
