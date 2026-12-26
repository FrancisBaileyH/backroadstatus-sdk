package com.backroadstatus.sdk.core

import kotlinx.serialization.json.JsonObject
import android.content.Context
import androidx.activity.ComponentActivity

/**
 * Entry point for the BackroadStatus SDK.
 *
 * Call [configure] once at app startup (typically from `Application.onCreate`),
 * then use [signIn] to kick off OAuth and [me] / other methods to read data.
 */
class BackroadStatus private constructor() {

    data class Config(
        val clientId: String,
        /** e.g. `com.yourcompany.yourapp://oauth/callback` */
        val redirectUri: String,
        /** e.g. `https://backroadstatus.com` */
        val issuer: String,
    )

    internal var config: Config? = null
        private set

    internal val auth = Auth()
    internal val api = ApiClient()
    internal val search = SearchClient(apiClient = api)

    val isAuthenticated: Boolean get() = auth.hasValidToken

    /**
     * Configures the SDK and restores any persisted auth state from disk.
     * Pass an application context — a longer-lived context (e.g. an
     * Activity) is fine too but the context is retained internally for
     * encrypted-prefs and queue initialization, so prefer the app context.
     */
    fun configure(context: Context, config: Config) {
        this.config = config
        auth.restore(context.applicationContext)
        // Match iOS: eager-init the geometry singleton so the sync
        // cachedRoad() path works as soon as the SDK is configured,
        // instead of silently returning null until someone awaits
        // GeometryStore.shared(context) explicitly.
        GeometryStore.bootstrap(context)
    }

    suspend fun signIn(
        activity: ComponentActivity,
        scopes: List<String> = defaultScopes,
    ) {
        val config = requireConfig()
        auth.signIn(activity, config, scopes)
    }

    /**
     * Convenience gate for host-app "sign in to continue" buttons. Returns
     * immediately if the user is already signed in; otherwise presents the
     * OAuth flow via [activity] and awaits its result. Rethrows whatever
     * [signIn] would — including the user-cancelled-the-OAuth-sheet case —
     * so callers can distinguish "user bailed, don't proceed" from a happy
     * path.
     *
     * Use this at action-trigger points (e.g. a "Create Report" tap) rather
     * than at view-open time: it lets unauthenticated users browse the
     * surrounding UI and only prompts them when they try to do something
     * that actually needs an identity.
     */
    suspend fun ensureAuthenticated(
        activity: ComponentActivity,
        scopes: List<String> = defaultScopes,
    ) {
        if (isAuthenticated) return
        signIn(activity, scopes)
    }

    fun signOut(context: Context) {
        auth.signOut(context.applicationContext)
    }

    /** Syncs user content through the configured issuer and normal token refresh path. */
    suspend fun syncContent(context: Context, request: JsonObject): JsonObject {
        val config = requireConfig()
        return api.syncContent(tokenProvider(context), config.issuer, request)
    }

    suspend fun me(context: Context): MeResponse {
        val config = requireConfig()
        return api.me(tokenProvider(context), config.issuer)
    }

    /**
     * Public profile for the user with the given [id]: display name, location,
     * join date, vehicles, contribution totals, achievements, and badges.
     * Email is not included — use [me] for the caller's email.
     */
    suspend fun profile(context: Context, id: String): Profile {
        val config = requireConfig()
        return api.profile(tokenProvider(context), config.issuer, id)
    }

    suspend fun createBulletin(context: Context, input: CreateBulletinInput): Bulletin {
        val config = requireConfig()
        return api.createBulletin(tokenProvider(context), config.issuer, input)
    }

    /**
     * Updates an existing bulletin via `PUT /bulletins/{id}`. Edits
     * bypass the submission queue — the server enforces a 7-day edit
     * window and ownership; callers should guard the UI accordingly.
     */
    suspend fun updateBulletin(context: Context, id: String, input: UpdateBulletinInput): Bulletin {
        val config = requireConfig()
        return api.updateBulletin(tokenProvider(context), config.issuer, id, input)
    }

    /**
     * Deletes a bulletin via `DELETE /bulletins/{id}`. Online-only (no
     * queue). Server enforces a 48-hour delete window and ownership.
     */
    suspend fun deleteBulletin(context: Context, id: String) {
        val config = requireConfig()
        api.deleteBulletin(tokenProvider(context), config.issuer, id)
    }

    /**
     * Fetches full road geometry for a path. The composer uses this as the
     * primary source and falls back to tile-based stitching if this throws.
     *
     * Successful responses are also upserted into [GeometryStore] so the
     * next [cachedRoad] read for this id returns fresh data — important
     * when an offline pack carries stale conditions and the user taps the
     * road's "Add Bulletin" before any other refresh path has run.
     */
    suspend fun road(context: Context, id: String): RoadDetail {
        val config = requireConfig()
        val detail = api.road(tokenProvider(context), config.issuer, id)
        GeometryStore.sharedOrNull()?.upsert(detail)
        return detail
    }

    /**
     * One page of bulletins for the given road, newest first. Server clamps
     * [pageSize] to [1, 100] and [page] to >= 0; defaults mirror the server
     * (`pageSize = 20`). Not cached offline — call sites should surface the
     * resulting error when the network is unreachable.
     */
    suspend fun bulletinsForPath(
        context: Context,
        id: String,
        page: Int = 0,
        pageSize: Int = 20,
    ): BulletinPage {
        val config = requireConfig()
        return api.bulletinsForPath(tokenProvider(context), config.issuer, id, page, pageSize)
    }

    /**
     * Global recent-bulletins feed across all roads, newest first. Mirrors
     * the server's `/bulletins/feed` endpoint used by the web home page.
     * Not cached offline — the recent view is intended for live use.
     */
    suspend fun bulletinsFeed(
        context: Context,
        page: Int = 0,
        pageSize: Int = 20,
    ): BulletinPage {
        val config = requireConfig()
        return api.bulletinsFeed(tokenProvider(context), config.issuer, page, pageSize)
    }

    /**
     * Captures `auth` and `config` in a closure the API layer invokes to
     * fetch a bearer token — once at the start of each request, and again
     * (with `forceRefresh = true`) only when the first attempt comes back
     * 401. See [ApiClient] for the retry contract.
     */
    internal fun tokenProvider(context: Context): TokenProvider {
        val appContext = context.applicationContext
        return { forceRefresh -> auth.accessToken(appContext, forceRefresh) }
    }

    /**
     * Canonical geometry for [id] out of the offline cache, if the host app
     * pre-downloaded the containing region via [downloadGeometry].
     * Non-blocking — safe to call before falling back to [road].
     */
    fun cachedRoad(id: String): RoadDetail? = GeometryStore.sharedOrNull()?.road(id)

    /**
     * Streams canonical road geometry for every road inside [bounds] from
     * `/api/integrations/v1/paths/geometry.ndjson` and stores each in the
     * on-disk cache, keyed by road id, then served by [cachedRoad] — call
     * this alongside your MapLibre offline pack download so the composer
     * has full-resolution geometry when the user taps a road offline.
     *
     * The bulk endpoint returns unsimplified canonical geometry, so
     * condition-rating points produced from cached coords match the
     * server's record exactly — unlike anything derived from tile-rendered
     * (DP-simplified) MVT.
     *
     * [onProgress] fires off the main thread; hop to Main to update UI.
     */
    suspend fun downloadGeometry(
        context: Context,
        bounds: GeographicBounds,
        onProgress: (GeometryDownloader.Progress) -> Unit = {},
    ) {
        requireConfig()
        GeometryDownloader().download(context, bounds, onProgress = onProgress)
    }

    /**
     * Uploads raw image bytes as a draft photo. The returned `reference` is
     * what you include in `CreateBulletinInput.photos[].reference` on submit.
     */
    suspend fun uploadDraftPhoto(
        context: Context,
        data: ByteArray,
        fileName: String = "photo.jpg",
    ): DraftPhoto {
        val config = requireConfig()
        return api.uploadDraftPhoto(tokenProvider(context), config.issuer, data, fileName)
    }

    /**
     * Search suggestions for [query]. Results may be places (addresses, POIs)
     * or roads; use [geocodePlace] to resolve the chosen suggestion's
     * coordinates. Host apps that want to merge in third-party geocoder
     * results should do so above this call.
     */
    suspend fun searchPlaces(query: String, limit: Int = 5): List<SearchSuggestion> {
        val config = requireConfig()
        return search.suggestions(config.issuer, query, limit)
    }

    /**
     * Resolves a [SearchSuggestion.id] into coordinates plus the raw
     * `place_type` metadata. For roads, call [road] with the same id to
     * pull full geometry.
     */
    suspend fun geocodePlace(id: String): GeocodeResult {
        val config = requireConfig()
        return search.geocode(config.issuer, id)
    }

    internal fun requireConfig(): Config = config ?: throw BackroadStatusError.NotConfigured

    companion object {
        /** Default OAuth scopes requested at sign-in. */
        val defaultScopes: List<String> = listOf("bulletins:read", "bulletins:write", "profile:read")

        /**
         * Testing-only knob: when true, every API call throws immediately
         * as if the network were unreachable. Useful for validating offline
         * fallback paths without actually airplane-moding the device.
         */
        @JvmStatic
        var simulateOffline: Boolean = false

        @JvmStatic
        val shared: BackroadStatus = BackroadStatus()

        /**
         * One-shot bootstrap matching the iOS `BackroadStatus.configure(...)`
         * static entry point.
         */
        @JvmStatic
        fun configure(context: Context, clientId: String, redirectUri: String, issuer: String) {
            shared.configure(context, Config(clientId, redirectUri, issuer))
        }
    }
}
