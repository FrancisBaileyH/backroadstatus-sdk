package com.backroadstatus.sdk.core

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit

/**
 * Streams canonical road geometry for every road inside an offline
 * region's bbox and stuffs each road into [GeometryStore] keyed by road
 * id. Single HTTP request — the server emits one NDJSON line per road.
 *
 * No known total ahead of time, so [Progress] reports a running
 * [Progress.completedRoads] count and a terminal [Progress.isComplete]
 * flag; host apps show a counter or an indeterminate spinner.
 *
 * Uses its own [OkHttpClient] so it doesn't compete with the host app's
 * map-SDK HTTP client for connections.
 */
class GeometryDownloader {
    data class Progress(
        val completedRoads: Int,
        /**
         * True on the final [onProgress] callback after the stream ends
         * cleanly. Stays false for every intermediate update.
         */
        val isComplete: Boolean,
    )

    private val api: ApiClient = ApiClient(
        OkHttpClient.Builder()
            .connectTimeout(30, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .callTimeout(300, TimeUnit.SECONDS)
            .build(),
    )

    /**
     * Streams every road in [bounds] from the server and writes each into
     * [GeometryStore]. Throws [BackroadStatusError.ApiError] with status
     * 400 if the bbox covers more than the server's area cap.
     *
     * [onProgress] fires on an unspecified dispatcher after each road is
     * stored; hop to Main before updating UI.
     */
    suspend fun download(
        context: Context,
        bounds: GeographicBounds,
        onProgress: (Progress) -> Unit = {},
    ) = withContext(Dispatchers.IO) {
        // Pinned to IO because the stream does blocking socket reads via
        // OkHttp's BufferedSource.readUtf8Line(); any caller that passes
        // Dispatchers.Main (or an Android app scope on Main) would trip
        // StrictMode's NetworkOnMainThreadException mid-stream, aborting
        // the download with whatever roads had already landed in
        // GeometryStore. Owning the dispatcher here means callers can
        // invoke us safely from any coroutine context.
        val config = BackroadStatus.shared.requireConfig()
        val tokenProvider = BackroadStatus.shared.tokenProvider(context)

        val store = GeometryStore.shared(context)
        var completed = 0

        api.streamPathsGeometry(config.issuer, tokenProvider, bounds) { road ->
            store.upsert(road)
            completed += 1
            onProgress(Progress(completedRoads = completed, isComplete = false))
        }

        onProgress(Progress(completedRoads = completed, isComplete = true))
    }
}
