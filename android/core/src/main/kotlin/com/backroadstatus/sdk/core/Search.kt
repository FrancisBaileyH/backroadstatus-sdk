package com.backroadstatus.sdk.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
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
 * One match from the search suggestions endpoint. Pass [id] back to
 * [BackroadStatus.geocodePlace] to resolve coordinates. Results may be
 * either places (addresses, POIs) or roads.
 *
 * Host apps that want to merge these with third-party geocoder results
 * (e.g. ArcGIS, Mapbox) should do so above the SDK — the SDK deliberately
 * stays scoped to BackroadStatus's own backend.
 */
data class SearchSuggestion(
    val id: String,
    val text: String,
)

/**
 * Resolved location from the geocode endpoint. [coordinates] is `[lon, lat]`.
 * Inspect [placeTypes] (or [isRoad]) to distinguish a road from a place/POI —
 * both share this shape.
 */
data class GeocodeResult(
    val id: String,
    /** Human-readable label, e.g. `"Main Entrance, 3935 Kincaid St, Burnaby, BC"`. */
    val name: String,
    /** `[lon, lat]`. */
    val coordinates: List<Double>,
    /**
     * Raw `place_type` array from the server, e.g. `["road"]`. Kept as plain
     * strings so new server-side values don't break decoding.
     */
    val placeTypes: List<String>,
) {
    val isRoad: Boolean get() = placeTypes.contains("road")
}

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

    suspend fun suggestions(issuer: String, query: String, limit: Int): List<SearchSuggestion> {
        if (BackroadStatus.simulateOffline) throw BackroadStatusError.SimulatedOffline
        val url = "${issuer.trimEnd('/')}/api/place/search/suggestions".toHttpUrl().newBuilder()
            .addQueryParameter("query", query)
            .addQueryParameter("limit", limit.toString())
            .build()
        val request = Request.Builder().url(url).get().header("Accept", "application/json").build()
        val (body, resp) = execute(request)
        if (!resp.isSuccessful) throw BackroadStatusError.ApiError(resp.code, body)
        val suggestions = json.parseToJsonElement(body).jsonObject["suggestions"]?.jsonArray ?: JsonArray(emptyList())
        return suggestions.mapNotNull { el ->
            val o = el.jsonObject
            val id = o["placeId"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val text = o["text"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            SearchSuggestion(id = id, text = text)
        }
    }

    suspend fun geocode(issuer: String, id: String): GeocodeResult {
        if (BackroadStatus.simulateOffline) throw BackroadStatusError.SimulatedOffline
        val url = "${issuer.trimEnd('/')}/api/place/geocode".toHttpUrl().newBuilder()
            .addQueryParameter("id", id)
            .build()
        val request = Request.Builder().url(url).get().header("Accept", "application/json").build()
        val (body, resp) = execute(request)
        if (!resp.isSuccessful) throw BackroadStatusError.ApiError(resp.code, body)
        val place = json.parseToJsonElement(body).jsonObject["place"]?.jsonObject
            ?: throw BackroadStatusError.ApiError(200, "Geocode response did not contain a place")
        val featureId = place["id"]?.jsonPrimitive?.contentOrNull
            ?: throw BackroadStatusError.ApiError(200, "Geocode response missing id")
        val text = place["text"]?.jsonPrimitive?.contentOrNull.orEmpty()
        val name = place["place_name"]?.jsonPrimitive?.contentOrNull ?: text
        val coordinates = place["geometry"]?.jsonObject?.get("coordinates")?.jsonArray
            ?.mapNotNull { it.jsonPrimitive.doubleOrNull }
            ?: throw BackroadStatusError.ApiError(200, "Geocode response missing coordinates")
        val placeTypes = place["place_type"]?.jsonArray
            ?.mapNotNull { it.jsonPrimitive.contentOrNull }
            .orEmpty()
        return GeocodeResult(id = featureId, name = name, coordinates = coordinates, placeTypes = placeTypes)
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
