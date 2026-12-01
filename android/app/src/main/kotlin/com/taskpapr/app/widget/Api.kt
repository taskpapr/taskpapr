package com.taskpapr.app.widget

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

/** A Today task as the widget needs it. */
data class TodayTask(val id: Long, val title: String, val todayOrder: Int?, val position: Int)

/** What a call to the server came back with. */
sealed interface ApiResult<out T> {
    data class Ok<T>(val value: T) : ApiResult<T>
    /** 401: the key was revoked, mistyped or belongs to a deleted account. */
    data object Unauthorized : ApiResult<Nothing>
    /** 402: the account's trial or subscription has ended. */
    data object SubscriptionRequired : ApiResult<Nothing>
    /** Anything else: no network, server error, unexpected response. */
    data class Failed(val reason: String) : ApiResult<Nothing>
}

/**
 * The few taskpapr API calls the widget makes, authenticated with the user's
 * API key (Authorization: Bearer tp_…). Plain HttpURLConnection and org.json:
 * no HTTP or JSON libraries (tenet 12).
 */
class Api(private val origin: String, private val apiKey: String) {

    constructor(context: Context, apiKey: String) : this(Connection.origin(context), apiKey)

    /** GET /api/me → the account's display name (used to confirm a key). */
    suspend fun me(): ApiResult<String> = request("GET", "/api/me") { body ->
        val o = JSONObject(body)
        o.optString("display_name").ifBlank { o.optString("email").ifBlank { "your account" } }
    }

    /**
     * GET /api/tasks → Today's not-done tasks, in the same order as the web
     * app's Today list (todayTasksSorted() in public/app.js): today_order
     * first (unset sorts last), then position. The sort is stable and the API
     * returns tasks by tile, then position, as the web app sees them.
     */
    suspend fun todayTasks(): ApiResult<List<TodayTask>> = request("GET", "/api/tasks") { body ->
        val arr = JSONArray(body)
        (0 until arr.length()).map(arr::getJSONObject)
            .filter { isFlagged(it.opt("today_flag")) && it.optString("status") != "done" }
            .map {
                TodayTask(
                    id = it.getLong("id"),
                    title = it.optString("title"),
                    todayOrder = if (it.isNull("today_order")) null else it.optInt("today_order"),
                    position = it.optInt("position"),
                )
            }
            .sortedWith(compareBy<TodayTask> { it.todayOrder ?: 9999 }.thenBy { it.position })
    }

    /** PATCH /api/tasks/:id {status: "done"}. */
    suspend fun complete(taskId: Long): ApiResult<Unit> =
        request("PATCH", "/api/tasks/$taskId", JSONObject().put("status", "done").toString()) { }

    // SQLite returns 0/1, Postgres true/false.
    private fun isFlagged(v: Any?) = when (v) {
        is Boolean -> v
        is Number -> v.toInt() != 0
        is String -> v == "1" || v == "true"
        else -> false
    }

    private suspend fun <T> request(
        method: String,
        path: String,
        jsonBody: String? = null,
        parse: (String) -> T,
    ): ApiResult<T> = withContext(Dispatchers.IO) {
        val conn = try {
            URL(origin + path).openConnection() as HttpURLConnection
        } catch (e: Exception) {
            return@withContext ApiResult.Failed("bad server address")
        }
        try {
            conn.requestMethod = method
            conn.connectTimeout = 15_000
            conn.readTimeout = 15_000
            conn.instanceFollowRedirects = false
            conn.setRequestProperty("Authorization", "Bearer $apiKey")
            conn.setRequestProperty("Accept", "application/json")
            if (jsonBody != null) {
                conn.doOutput = true
                conn.setRequestProperty("Content-Type", "application/json")
                conn.outputStream.use { it.write(jsonBody.toByteArray(Charsets.UTF_8)) }
            }
            when (val code = conn.responseCode) {
                in 200..299 -> {
                    val body = conn.inputStream.bufferedReader().use { it.readText() }
                    try {
                        ApiResult.Ok(parse(body))
                    } catch (e: Exception) {
                        ApiResult.Failed("unexpected response from the server")
                    }
                }
                401 -> ApiResult.Unauthorized
                402 -> ApiResult.SubscriptionRequired
                else -> ApiResult.Failed("server error $code")
            }
        } catch (e: IOException) {
            ApiResult.Failed("offline or server unreachable")
        } finally {
            conn.disconnect()
        }
    }
}
