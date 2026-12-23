package com.backroadstatus.sdk.core

import android.util.Log
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.IOException
import java.util.UUID
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Hands back a fresh bearer token. `forceRefresh` is set when the server
 * rejects the previous token with 401 — [ApiClient] retries each request
 * exactly once with `forceRefresh = true` so stale/revoked access tokens
 * get rotated transparently instead of surfacing as auth errors.
 */
typealias TokenProvider = suspend (forceRefresh: Boolean) -> String

internal class ApiClient(
    private val client: OkHttpClient = defaultClient,
) {
    companion object {
        private const val TAG = "BackroadStatus"
        private val defaultClient: OkHttpClient = OkHttpClient.Builder().build()
        private val jsonMediaType = "application/json".toMediaType()
        private val jpegMediaType = "image/jpeg".toMediaType()
        internal val json: Json = Json {
            ignoreUnknownKeys = true
            encodeDefaults = true
            explicitNulls = false
        }
    }

    /**
     * Streams canonical geometry for every road inside [bounds] from the
     * server's NDJSON endpoint, invoking [onRoad] as each line is parsed.
     * One line per road, same shape as `/paths/{id}`. A dropped connection
     * mid-stream aborts with the partial state already in the caller's
     * callback — there is no server-side resume cursor.
     */
    suspend fun streamPathsGeometry(
        issuer: String,
        tokenProvider: TokenProvider,
        bounds: GeographicBounds,
        onRoad: suspend (RoadDetail) -> Unit,
    ) {
        val bbox = "${bounds.westLongitude},${bounds.southLatitude}," +
            "${bounds.eastLongitude},${bounds.northLatitude}"
        val url = "${integrationsV1(issuer)}/paths/geometry.ndjson?bbox=$bbox"
        val response = streamWithAuthRetry(tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .get()
                .header("Authorization", "Bearer $token")
                .header("Accept", "application/x-ndjson")
                .build()
        }
        response.use { resp ->
            if (!resp.isSuccessful) {
                val body = resp.body?.string().orEmpty()
                throw BackroadStatusError.ApiError(resp.code, body)
            }
            val source = resp.body?.source() ?: return
            while (true) {
                val line = source.readUtf8Line() ?: break
                if (line.isBlank()) continue
                val dto = try {
                    json.decodeFromString(IntegrationPathDTO.serializer(), line)
                } catch (t: Throwable) {
                    Log.w(TAG, "Skipping malformed NDJSON line: ${t.message}")
                    continue
                }
                onRoad(dto.toRoadDetail())
            }
        }
    }

    suspend fun syncContent(tokenProvider: TokenProvider, issuer: String, request: JsonObject): JsonObject {
        val url = "${integrationsV1(issuer)}/content/sync"
        return postDecoded(url, tokenProvider, json.encodeToString(JsonObject.serializer(), request))
    }

    suspend fun me(tokenProvider: TokenProvider, issuer: String): MeResponse {
        val url = "${integrationsV1(issuer)}/me"
        return getDecoded(url, tokenProvider)
    }

    suspend fun profile(tokenProvider: TokenProvider, issuer: String, id: String): Profile {
        val url = "${integrationsV1(issuer)}/profile/$id"
        return getDecoded(url, tokenProvider)
    }

    suspend fun createBulletin(
        tokenProvider: TokenProvider,
        issuer: String,
        input: CreateBulletinInput,
    ): Bulletin {
        val url = "${integrationsV1(issuer)}/bulletins"
        val bodyString = json.encodeToString(CreateBulletinInput.serializer(), input)
        return postDecoded(url, tokenProvider, bodyString)
    }

    suspend fun updateBulletin(
        tokenProvider: TokenProvider,
        issuer: String,
        id: String,
        input: UpdateBulletinInput,
    ): Bulletin {
        val url = "${integrationsV1(issuer)}/bulletins/$id"
        val bodyString = json.encodeToString(UpdateBulletinInput.serializer(), input)
        return putDecoded(url, tokenProvider, bodyString)
    }

    suspend fun deleteBulletin(
        tokenProvider: TokenProvider,
        issuer: String,
        id: String,
    ) {
        val url = "${integrationsV1(issuer)}/bulletins/$id"
        val (bodyString, http) = fetchWithAuthRetry(tokenProvider) { token ->
            Request.Builder().url(url).delete().applyCommonHeaders(token).build()
        }
        if (!http.isSuccessful) {
            Log.w(TAG, "${http.code} DELETE $url — body: ${bodyString.take(500)}")
            throw BackroadStatusError.ApiError(http.code, bodyString)
        }
    }

    suspend fun road(tokenProvider: TokenProvider, issuer: String, id: String): RoadDetail {
        val url = "${integrationsV1(issuer)}/paths/$id"
        val (bodyString, http) = fetchWithAuthRetry(tokenProvider) { token ->
            Request.Builder().url(url).get().applyCommonHeaders(token).build()
        }
        if (!http.isSuccessful) throw BackroadStatusError.ApiError(http.code, bodyString)
        return try {
            json.decodeFromString(IntegrationPathDTO.serializer(), bodyString).toRoadDetail()
        } catch (t: Throwable) {
            throw BackroadStatusError.ApiError(
                http.code,
                "Decode failed: ${t.message}. Body preview: ${bodyString.take(500)}",
            )
        }
    }

    suspend fun bulletinsForPath(
        tokenProvider: TokenProvider,
        issuer: String,
        pathId: String,
        page: Int,
        pageSize: Int,
    ): BulletinPage {
        val url = "${integrationsV1(issuer)}/paths/$pathId/bulletins?page=$page&pageSize=$pageSize"
        return getDecoded(url, tokenProvider)
    }

    suspend fun bulletinsFeed(
        tokenProvider: TokenProvider,
        issuer: String,
        page: Int,
        pageSize: Int,
    ): BulletinPage {
        val url = "${integrationsV1(issuer)}/bulletins/feed?page=$page&pageSize=$pageSize"
        return getDecoded(url, tokenProvider)
    }

    suspend fun uploadDraftPhoto(
        tokenProvider: TokenProvider,
        issuer: String,
        data: ByteArray,
        fileName: String,
    ): DraftPhoto {
        val url = "${integrationsV1(issuer)}/draft/upload"
        val boundary = "BackroadStatus-${UUID.randomUUID()}"
        val body = multipartBody(boundary, "file", fileName, data)
        val (bodyString, http) = fetchWithAuthRetry(tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .post(body.toRequestBody("multipart/form-data; boundary=$boundary".toMediaType()))
                .header("Authorization", "Bearer $token")
                .header("Accept", "application/json")
                .build()
        }
        if (!http.isSuccessful) {
            Log.w(TAG, "${http.code} $url — body: ${bodyString.take(500)}")
            throw BackroadStatusError.ApiError(http.code, bodyString)
        }
        return try {
            json.decodeFromString(DraftPhoto.serializer(), bodyString)
        } catch (t: Throwable) {
            throw BackroadStatusError.ApiError(http.code, "Decode failed: ${t.message}. Body preview: ${bodyString.take(500)}")
        }
    }

    // MARK: Request helpers

    private fun integrationsV1(issuer: String): String {
        val trimmed = issuer.trimEnd('/')
        return "$trimmed/api/integrations/v1"
    }

    private fun Request.Builder.applyCommonHeaders(token: String): Request.Builder {
        header("Authorization", "Bearer $token")
        header("Accept", "application/json")
        return this
    }

    private suspend inline fun <reified T> getDecoded(
        url: String,
        noinline tokenProvider: TokenProvider,
    ): T = sendDecoded(url, tokenProvider) { token ->
        Request.Builder().url(url).get().applyCommonHeaders(token).build()
    }

    private suspend inline fun <reified T> postDecoded(
        url: String,
        noinline tokenProvider: TokenProvider,
        bodyString: String,
    ): T = sendDecoded(url, tokenProvider) { token ->
        Request.Builder()
            .url(url)
            .post(bodyString.toRequestBody(jsonMediaType))
            .applyCommonHeaders(token)
            .build()
    }

    private suspend inline fun <reified T> putDecoded(
        url: String,
        noinline tokenProvider: TokenProvider,
        bodyString: String,
    ): T = sendDecoded(url, tokenProvider) { token ->
        Request.Builder()
            .url(url)
            .put(bodyString.toRequestBody(jsonMediaType))
            .applyCommonHeaders(token)
            .build()
    }

    private suspend inline fun <reified T> sendDecoded(
        url: String,
        noinline tokenProvider: TokenProvider,
        noinline makeRequest: (String) -> Request,
    ): T {
        val (bodyString, http) = fetchWithAuthRetry(tokenProvider, makeRequest)
        if (!http.isSuccessful) {
            Log.w(TAG, "${http.code} $url — body: ${bodyString.take(1000)}")
            throw BackroadStatusError.ApiError(http.code, bodyString)
        }
        return try {
            json.decodeFromString(bodyString)
        } catch (t: Throwable) {
            Log.w(TAG, "Decode failed for $url: ${t.message}; preview: ${bodyString.take(500)}")
            throw BackroadStatusError.ApiError(
                http.code,
                "Decode failed: ${t.message}. Body preview: ${bodyString.take(500)}",
            )
        }
    }

    /**
     * Builds a request with the current access token and runs it; if the
     * server returns 401, forces a token refresh and retries exactly once.
     *
     * Covers two failure modes we can't tell apart from the client:
     * (1) AppAuth handing back a stale access token because its freshness
     * check short-circuited, and (2) the server revoking the token
     * mid-session before its expiry. In both cases a forced refresh is the
     * correct response.
     *
     * Only one retry attempt — if the refreshed token also gets a 401, the
     * caller surfaces it (typically means the refresh token itself is dead
     * and [Auth] will have already cleared local state).
     */
    private suspend fun fetchWithAuthRetry(
        tokenProvider: TokenProvider,
        makeRequest: (String) -> Request,
    ): Pair<String, Response> {
        if (BackroadStatus.simulateOffline) {
            throw BackroadStatusError.SimulatedOffline
        }
        val firstToken = tokenProvider(false)
        val firstReq = makeRequest(firstToken)
        val first = execute(firstReq)
        if (first.second.code != 401) return first

        Log.i(TAG, "401 ${firstReq.url} — forcing token refresh and retrying once")
        first.second.close()
        val refreshedToken = tokenProvider(true)
        val retryReq = makeRequest(refreshedToken)
        return execute(retryReq)
    }

    /**
     * Streaming counterpart to [fetchWithAuthRetry]: returns the open
     * [Response] without consuming the body, so the caller can read the
     * body incrementally. Same 401-retry policy — but the retry can only
     * fire on the response headers; a 401 arriving in the middle of a
     * stream isn't physically possible.
     */
    private suspend fun streamWithAuthRetry(
        tokenProvider: TokenProvider,
        makeRequest: (String) -> Request,
    ): Response {
        if (BackroadStatus.simulateOffline) {
            throw BackroadStatusError.SimulatedOffline
        }
        val firstToken = tokenProvider(false)
        val firstReq = makeRequest(firstToken)
        val firstResp = executeStream(firstReq)
        if (firstResp.code != 401) return firstResp

        Log.i(TAG, "401 ${firstReq.url} — forcing token refresh and retrying once")
        firstResp.close()
        val refreshedToken = tokenProvider(true)
        val retryReq = makeRequest(refreshedToken)
        return executeStream(retryReq)
    }

    private suspend fun executeStream(request: Request): Response =
        withContext(Dispatchers.IO) {
            suspendCancellableCoroutine { cont ->
                val call = client.newCall(request)
                cont.invokeOnCancellation { call.cancel() }
                call.enqueue(object : Callback {
                    override fun onFailure(call: Call, e: IOException) {
                        cont.resumeWithException(e)
                    }

                    override fun onResponse(call: Call, response: Response) {
                        cont.resume(response)
                    }
                })
            }
        }

    private suspend fun execute(request: Request): Pair<String, Response> =
        withContext(Dispatchers.IO) {
            val response = suspendCancellableCoroutine<Response> { cont ->
                val call = client.newCall(request)
                cont.invokeOnCancellation { call.cancel() }
                call.enqueue(object : Callback {
                    override fun onFailure(call: Call, e: IOException) {
                        cont.resumeWithException(e)
                    }

                    override fun onResponse(call: Call, response: Response) {
                        cont.resume(response)
                    }
                })
            }
            val body = response.body?.string().orEmpty()
            body to response
        }

    private fun multipartBody(
        boundary: String,
        fieldName: String,
        fileName: String,
        data: ByteArray,
    ): ByteArray {
        val newline = "\r\n"
        val prefix = buildString {
            append("--").append(boundary).append(newline)
            append("Content-Disposition: form-data; name=\"").append(fieldName)
                .append("\"; filename=\"").append(fileName).append("\"").append(newline)
            append("Content-Type: image/jpeg").append(newline).append(newline)
        }.toByteArray(Charsets.UTF_8)
        val suffix = "$newline--$boundary--$newline".toByteArray(Charsets.UTF_8)
        val out = ByteArray(prefix.size + data.size + suffix.size)
        System.arraycopy(prefix, 0, out, 0, prefix.size)
        System.arraycopy(data, 0, out, prefix.size, data.size)
        System.arraycopy(suffix, 0, out, prefix.size + data.size, suffix.size)
        return out
    }

}

// MARK: Public /api/integrations/v1/paths wire DTOs

@Serializable
internal data class IntegrationPathDTO(
    val id: String,
    val name: String,
    val aliases: List<String> = emptyList(),
    val location: String? = null,
    val region: String? = null,
    val description: String? = null,
    val lengthMeters: Double = 0.0,
    val lastConditionUpdate: Long = 0,
    val owner: String? = null,
    val notices: List<NoticeDTO> = emptyList(),
    val geometry: GeometryDTO,
    val features: List<FeatureDTO> = emptyList(),
) {
    fun toRoadDetail(): RoadDetail {
        val coordinates = flattenCoords(geometry.segments)
        val conditionPoints = geometry.segments.mapNotNull { seg ->
            seg.coordinates.lastOrNull()?.takeIf { it.size >= 2 }?.let {
                RoadConditionPoint(point = it, condition = seg.condition)
            }
        }
        val conditionSegments = geometry.segments.map {
            RoadConditionSegment(
                condition = it.condition,
                startMeters = it.startMeters,
                endMeters = it.endMeters,
                lastUpdatedAtMillis = it.lastUpdatedAt,
            )
        }
        return RoadDetail(
            id = id,
            name = name,
            coordinates = coordinates,
            features = features.mapNotNull {
                val fid = it.id ?: return@mapNotNull null
                RoadFeatureDetail(
                    id = fid,
                    type = it.type,
                    displayName = it.displayName,
                    description = it.description?.ifEmpty { null },
                    position = it.position,
                )
            },
            conditions = conditionPoints,
            aliases = aliases,
            location = location,
            region = region,
            owner = owner,
            roadDescription = description,
            lengthMeters = lengthMeters,
            lastConditionUpdateMillis = lastConditionUpdate,
            notices = notices.map {
                RoadNotice(title = it.title, message = it.message, type = it.type, category = it.category)
            },
            conditionSegments = conditionSegments,
        )
    }

    private fun flattenCoords(segments: List<SegmentDTO>): List<List<Double>> {
        val flat = ArrayList<List<Double>>()
        for (segment in segments) {
            for (coord in segment.coordinates) {
                if (flat.lastOrNull() != coord) flat.add(coord)
            }
        }
        return flat
    }
}

@Serializable
internal data class GeometryDTO(
    val type: String = "MultiLineString",
    val segments: List<SegmentDTO> = emptyList(),
)

@Serializable
internal data class SegmentDTO(
    val condition: String,
    val startMeters: Double,
    val endMeters: Double,
    val lastUpdatedAt: Long,
    /** Ordered `[lon, lat]` coords for this segment. */
    val coordinates: List<List<Double>>,
)

@Serializable
internal data class NoticeDTO(
    val title: String,
    val message: String,
    val type: String,
    val category: String,
)

@Serializable
internal data class FeatureDTO(
    val id: String? = null,
    val type: String,
    val displayName: String,
    val description: String? = null,
    val lastUpdatedAt: Long? = null,
    /** `[lon, lat]`. */
    val position: List<Double>,
)
