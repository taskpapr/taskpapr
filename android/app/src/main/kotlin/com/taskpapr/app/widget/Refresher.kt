package com.taskpapr.app.widget

import android.content.Context
import androidx.datastore.preferences.core.longPreferencesKey
import androidx.glance.appwidget.GlanceAppWidgetManager
import androidx.glance.appwidget.state.updateAppWidgetState
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.concurrent.TimeUnit

/**
 * Fetches Today from the server and redraws every widget. Called after the
 * widget's own actions, when the app is opened, when a widget is added, from
 * the footer's "tap to refresh", and every 15 minutes by WorkManager.
 */
object Refresher {
    private const val PERIODIC = "today-widget-periodic"
    private const val NOW = "today-widget-now"

    /** Bumped on every save so Glance recomposes with the new data. */
    internal val REVISION = longPreferencesKey("revision")

    private val mutex = Mutex()

    /** Completions whose request hasn't come back yet (this process only). */
    private val inFlight: MutableSet<Long> = java.util.concurrent.ConcurrentHashMap.newKeySet()

    /** Fetch now and redraw. Safe to call from anywhere; calls are serialised. */
    suspend fun refresh(context: Context) = mutex.withLock { refreshLocked(context.applicationContext) }

    private suspend fun refreshLocked(ctx: Context) {
        val key = Connection.apiKey(ctx)
        if (key == null) {
            redraw(ctx)
            return
        }
        val result = Api(ctx, key).todayTasks()
        // The key changed (reconnected or disconnected) while this fetch was
        // running: its result belongs to the old connection, so drop it.
        if (Connection.apiKey(ctx) != key) return
        val before = WidgetData.load(ctx)
        val after = when (result) {
            // Ticks still being sent stay pending (and untappable) until
            // their own completion finishes. Any other pending task is
            // settled by this fresh list: listed means still open.
            is ApiResult.Ok -> WidgetData(
                WidgetData.Status.OK, result.value, System.currentTimeMillis(),
                pending = before.pending.filterTo(mutableSetOf()) { id -> id in inFlight && result.value.any { it.id == id } },
            )
            // Hide tasks: a rejected key or a lapsed account means what's
            // cached may no longer be this person's current list.
            ApiResult.Unauthorized -> WidgetData(WidgetData.Status.UNAUTHORIZED)
            ApiResult.SubscriptionRequired -> WidgetData(WidgetData.Status.SUBSCRIPTION_REQUIRED)
            // Keep the last good list, labelled with when it was fetched.
            is ApiResult.Failed -> before.copy(status = WidgetData.Status.ERROR, error = result.reason)
        }
        WidgetData.save(ctx, after)
        redraw(ctx)
    }

    /**
     * Complete a task from the widget. The task is shown as pending (ticked,
     * not tappable) until the server's answer is known, so it can't be
     * completed twice: completing a recurring task twice would skip an
     * occurrence.
     */
    suspend fun complete(context: Context, taskId: Long) {
        val ctx = context.applicationContext
        val key = Connection.apiKey(ctx) ?: return refresh(ctx)
        mutex.withLock {
            val d = WidgetData.load(ctx)
            if (taskId in d.pending) return      // already being sent or unconfirmed
            inFlight += taskId
            WidgetData.save(ctx, d.copy(pending = d.pending + taskId))
            redraw(ctx)
        }
        val result = try {
            Api(ctx, key).complete(taskId)
        } finally {
            inFlight -= taskId
        }
        mutex.withLock {
            val d = WidgetData.load(ctx)
            when (result) {
                // Done on the server: drop it from the list straight away, so
                // even if the refresh below fails it can't be ticked again.
                is ApiResult.Ok -> WidgetData.save(
                    ctx, d.copy(tasks = d.tasks.filterNot { it.id == taskId }, pending = d.pending - taskId),
                )
                // Clearly not applied (the server answered with an error):
                // let the user try again.
                ApiResult.Unauthorized, ApiResult.SubscriptionRequired -> WidgetData.save(ctx, d.copy(pending = d.pending - taskId))
                // No answer (timeout, dropped connection): the server may or
                // may not have applied it. Keep it pending and let the refresh
                // find out; if the refresh fails too, it stays untappable until
                // a refresh succeeds (the error line offers a retry).
                is ApiResult.Failed -> {}
            }
            refreshLocked(ctx)
            if (result is ApiResult.Failed) {
                val after = WidgetData.load(ctx)
                val stillListed = after.tasks.any { it.id == taskId }
                when {
                    // The refresh worked and the task is still open: the
                    // completion never landed. Re-enable it and say so.
                    after.status == WidgetData.Status.OK && stillListed -> {
                        val title = after.tasks.first { it.id == taskId }.title
                        WidgetData.save(ctx, after.copy(
                            status = WidgetData.Status.ERROR,
                            error = "couldn\u2019t complete \u201c$title\u201d: ${result.reason}",
                        ))
                        redraw(ctx)
                    }
                    // The refresh worked and the task is gone: it was done.
                    after.status == WidgetData.Status.OK -> {}
                    // Still no answer: keep it pending, explain in the footer.
                    after.status == WidgetData.Status.ERROR -> {
                        WidgetData.save(ctx, after.copy(error = "couldn\u2019t confirm a completion: ${result.reason}"))
                        redraw(ctx)
                    }
                    else -> {}
                }
            }
        }
    }

    /** Forget the cached list (on connect/disconnect), atomically with refreshes. */
    suspend fun reset(context: Context) = mutex.withLock {
        WidgetData.clear(context.applicationContext)
        redraw(context.applicationContext)
    }

    /** Redraw every widget instance from the stored data. */
    suspend fun redraw(context: Context) {
        val manager = GlanceAppWidgetManager(context)
        val ids = manager.getGlanceIds(TodayWidget::class.java)
        val revision = System.nanoTime()
        for (id in ids) {
            updateAppWidgetState(context, id) { it[REVISION] = revision }
            TodayWidget().update(context, id)
        }
    }

    /** Queue an immediate refresh (no network constraint, so an offline
     *  phone shows "couldn't refresh" instead of silently waiting). */
    fun enqueueNow(context: Context) {
        WorkManager.getInstance(context).enqueueUniqueWork(
            NOW,
            ExistingWorkPolicy.REPLACE,
            OneTimeWorkRequestBuilder<RefreshWorker>().build(),
        )
    }

    /** Every 15 minutes (Android's minimum), only when there's a network. */
    fun schedulePeriodic(context: Context) {
        val request = PeriodicWorkRequestBuilder<RefreshWorker>(15, TimeUnit.MINUTES)
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .build()
        WorkManager.getInstance(context)
            .enqueueUniquePeriodicWork(PERIODIC, ExistingPeriodicWorkPolicy.KEEP, request)
    }

    fun cancelPeriodic(context: Context) {
        WorkManager.getInstance(context).cancelUniqueWork(PERIODIC)
    }
}

class RefreshWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        Refresher.refresh(applicationContext)
        // Failures are shown on the widget; retrying here would only spend battery.
        return Result.success()
    }
}
