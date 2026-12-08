package com.backroadstatus.sdk.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * One match from the BackroadStatus path index. Pass [id] back to
 * [BackroadStatus.searchPath] to resolve the full geometry.
 *
 * Host apps that want to merge these with third-party geocoder results
 * (e.g. ArcGIS, Mapbox) should do so above the SDK — the SDK deliberately
 * stays scoped to BackroadStatus's own backend.
 */
data class PathSearchSuggestion(
    val id: String,
    val name: String,
    val region: String,
)

internal class SearchClient(
    private val client: OkHttpClient = OkHttpClient.Builder().build(),
    private val apiClient: ApiClient,
) {
    companion object {
        private val json: Json = Json {
            ignoreUnknownKeys = true
            explicitNulls = false
        }
    }

    suspend fun suggestions(issuer: String, query: String, limit: Int): List<PathSearchSuggestion> {
        if (BackroadStatus.simulateOffline) throw BackroadStatusError.SimulatedOffline
        val url = "${issuer.trimEnd('/')}/api/paths/search/suggestions".toHttpUrl().newBuilder()
            .addQueryParameter("query", query)
            .addQueryParameter("limit", limit.toString())
            .build()
        val request = Request.Builder().url(url).get().header("Accept", "application/json").build()
        val (body, resp) = execute(request)
        if (!resp.isSuccessful) throw BackroadStatusError.ApiError(resp.code, body)
        val matches = json.parseToJsonElement(body).jsonObject["matches"]?.jsonArray ?: JsonArray(emptyList())
        return matches.mapNotNull { el ->
            val o = el.jsonObject
            val id = o["id"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val name = o["name"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val region = o["region"]?.jsonPrimitive?.contentOrNull.orEmpty()
            PathSearchSuggestion(id = id, name = name, region = region)
        }
    }

    suspend fun path(issuer: String, id: String): RoadDetail {
        if (BackroadStatus.simulateOffline) throw BackroadStatusError.SimulatedOffline
        val url = "${issuer.trimEnd('/')}/api/paths/search".toHttpUrl().newBuilder()
            .addQueryParameter("id", id)
            .build()
        val request = Request.Builder().url(url).get().header("Accept", "application/json").build()
        val (body, resp) = execute(request)
        if (!resp.isSuccessful) throw BackroadStatusError.ApiError(resp.code, body)
        val features = json.parseToJsonElement(body).jsonObject["features"]?.jsonArray ?: JsonArray(emptyList())
        return apiClient.decodeRoad(features, fallbackId = id)
            ?: throw BackroadStatusError.ApiError(200, "Path search response did not contain road geometry")
    }

    private suspend fun execute(request: Request): Pair<String, Response> =
        withContext(Dispatchers.IO) {
            val response = suspendCancellableCoroutine<Response> { cont ->
                val call = client.newCall(request)
                cont.invokeOnCancellation { call.cancel() }
                call.enqueue(object : Callback {
                    override fun onFailure(call: Call, e: IOException) { cont.resumeWithException(e) }
                    override fun onResponse(call: Call, response: Response) { cont.resume(response) }
                })
            }
            val body = response.body?.string().orEmpty()
            body to response
        }
}
