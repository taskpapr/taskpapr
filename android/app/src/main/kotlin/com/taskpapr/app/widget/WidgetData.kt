package com.taskpapr.app.widget

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * What the widget shows, kept in SharedPreferences so every widget instance
 * and every process (receiver, worker, action callbacks) sees the same thing.
 *
 * [tasks] and [fetchedAt] always describe the last *successful* fetch, and
 * the widget always shows [fetchedAt] next to them, so data is never
 * presented as fresher than it is (tenets 5 and 15).
 */
data class WidgetData(
    val status: Status,
    val tasks: List<TodayTask> = emptyList(),
    /** Wall-clock millis of the last successful fetch; 0 = never. */
    val fetchedAt: Long = 0,
    /** Why the last refresh or action failed, when [status] is ERROR. */
    val error: String? = null,
    /** Tasks whose completion is being sent right now. */
    val pending: Set<Long> = emptySet(),
) {
    enum class Status {
        /** No API key yet. */
        NOT_CONNECTED,
        /** Last refresh worked (or none has finished yet: fetchedAt == 0). */
        OK,
        /** Last refresh or action failed; tasks are from fetchedAt. */
        ERROR,
        /** The key was rejected (401): tasks are hidden until reconnected. */
        UNAUTHORIZED,
        /** The account's subscription has ended (402). */
        SUBSCRIPTION_REQUIRED,
    }

    companion object {
        private const val PREFS = "widget_data"
        private const val KEY = "data"

        fun load(context: Context): WidgetData {
            val connected = Connection.isConnected(context)
            val raw = prefs(context).getString(KEY, null)
            val data = raw?.let { runCatching { fromJson(JSONObject(it)) }.getOrNull() }
                ?: WidgetData(Status.OK)
            return when {
                !connected -> WidgetData(Status.NOT_CONNECTED)
                data.status == Status.NOT_CONNECTED -> WidgetData(Status.OK)
                else -> data
            }
        }

        fun save(context: Context, data: WidgetData) {
            prefs(context).edit().putString(KEY, toJson(data).toString()).commit()
        }

        /** Forget everything (on disconnect or when a different key is entered). */
        fun clear(context: Context) {
            prefs(context).edit().remove(KEY).commit()
        }

        private fun prefs(context: Context) =
            context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        private fun toJson(d: WidgetData) = JSONObject().apply {
            put("status", d.status.name)
            put("fetchedAt", d.fetchedAt)
            d.error?.let { put("error", it) }
            put("pending", JSONArray(d.pending.toList()))
            put("tasks", JSONArray().apply {
                d.tasks.forEach { t ->
                    put(JSONObject().apply {
                        put("id", t.id)
                        put("title", t.title)
                        t.todayOrder?.let { put("todayOrder", it) }
                        put("position", t.position)
                    })
                }
            })
        }

        private fun fromJson(o: JSONObject): WidgetData {
            val tasks = o.optJSONArray("tasks") ?: JSONArray()
            val pending = o.optJSONArray("pending") ?: JSONArray()
            return WidgetData(
                status = runCatching { Status.valueOf(o.getString("status")) }.getOrDefault(Status.OK),
                fetchedAt = o.optLong("fetchedAt"),
                error = if (o.has("error")) o.getString("error") else null,
                pending = (0 until pending.length()).map(pending::getLong).toSet(),
                tasks = (0 until tasks.length()).map(tasks::getJSONObject).map {
                    TodayTask(
                        id = it.getLong("id"),
                        title = it.getString("title"),
                        todayOrder = if (it.has("todayOrder")) it.getInt("todayOrder") else null,
                        position = it.optInt("position"),
                    )
                },
            )
        }
    }
}
