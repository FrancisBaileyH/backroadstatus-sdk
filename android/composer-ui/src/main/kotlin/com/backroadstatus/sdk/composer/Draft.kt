package com.backroadstatus.sdk.composer

import android.content.Context
import android.util.Log
import com.backroadstatus.sdk.core.RoadDetail
import com.backroadstatus.sdk.core.VehicleCategory
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.Json
import java.io.File

/**
 * Per-photo metadata persisted with a draft. The bytes live in a sidecar
 * file at `DraftPhotos/<id>.jpg` so the draft JSON stays small and cheap
 * to rewrite on every keystroke. [reference] is populated when the photo
 * has made it up to the server; null means it still needs uploading.
 */
@Serializable
data class DraftPhotoMeta(
    val id: String,
    val caption: String,
    val reference: String? = null,
)

/**
 * Snapshot of composer state persisted so the user can close the app in
 * the middle of writing a report (offline-while-driving, interruption,
 * plain forgetfulness) and pick up right where they left off.
 */
@Serializable
data class Draft(
    /**
     * SDK-internal draft id. Separate from [clientSubmissionId] which is
     * what the server dedupes on; keeping them distinct lets us iterate
     * the draft without rotating the idempotency key.
     */
    val id: String,
    /**
     * Stable across the draft's lifetime so retries after Submit always
     * dedupe on the server, even across app relaunches.
     */
    val clientSubmissionId: String,
    val roadId: String,
    val roadName: String? = null,
    val createdAt: Long,
    val updatedAt: Long,
    /** Epoch milliseconds for the report date. */
    val reportDate: Long,
    val description: String,
    val startStep: Float,
    val conditions: List<ConditionEntry>,
    val verifyMode: Boolean,
    val verifyValues: List<Float>,
    val featureStatuses: Map<String, FeatureStatus>,
    val featureChangeTypes: Map<String, String>,
    val featureChangeComments: Map<String, String>,
    val featureRemoved: Map<String, Boolean>,
    val createdFeatures: List<CreatedFeature>,
    /**
     * Vehicle categories the user ticked under "Modes of Travel". Optional
     * on the API side; composer caps selection at 3.
     */
    val vehicles: List<VehicleCategory> = emptyList(),
    /**
     * Photos attached to the draft. Bytes live at `DraftPhotos/<id>.jpg`;
     * the meta here carries id + caption + the upload reference once the
     * server has it.
     */
    val photos: List<DraftPhotoMeta> = emptyList(),
    /**
     * Photos attached to individual features. Keys are discovered
     * feature ids or created features' `id`. Bytes live in the same
     * `DraftPhotos/<id>.jpg` sidecar as road-level photos.
     */
    val featurePhotos: Map<String, List<DraftPhotoMeta>> = emptyMap(),
    /**
     * Snapshot of the road detail at the time the draft was last saved.
     * Lets the composer render the map and populate the condition slider
     * without hitting `/paths/{id}` — critical for offline resume where
     * the user zoomed over, tapped a road, and saved a draft before
     * losing signal. A live fetch still runs in the background once
     * online and upgrades this cache if the geometry gets richer.
     */
    val cachedRoad: RoadDetail? = null,
)

/**
 * Multi-draft store backed by one JSON file per draft under
 * `BackroadStatus/Drafts/<draftId>.json` in app internal storage.
 *
 * One draft per road is the rule: the composer looks up by `roadId` when
 * opening, so two reports for the same road share a single draft slot and
 * auto-resume. Different roads can each have their own in-flight draft,
 * which is what lets the Pending Bulletins view list them.
 */
class DraftStore internal constructor(
    private val draftsDirectory: File,
    private val photosDirectory: File,
) {
    private val _drafts = MutableStateFlow<List<Draft>>(emptyList())
    val drafts: StateFlow<List<Draft>> = _drafts.asStateFlow()

    init {
        draftsDirectory.mkdirs()
        migrateLegacyDraftIfNeeded(draftsDirectory)
        _drafts.value = loadAllFromDisk(draftsDirectory)
    }

    fun draft(forRoadId: String): Draft? = _drafts.value.firstOrNull { it.roadId == forRoadId }

    fun draftById(id: String): Draft? = _drafts.value.firstOrNull { it.id == id }

    fun save(draft: Draft) {
        val updated = draft.copy(updatedAt = System.currentTimeMillis())
        try {
            val encoded = json.encodeToString(Draft.serializer(), updated)
            fileFor(updated.id).writeText(encoded, Charsets.UTF_8)
            _drafts.value = _drafts.value.toMutableList().apply {
                val i = indexOfFirst { it.id == updated.id }
                if (i >= 0) set(i, updated) else add(updated)
            }.sortedByDescending { it.updatedAt }
        } catch (t: Throwable) {
            Log.w("BackroadStatus", "Failed to persist draft: ${t.message}")
        }
    }

    /** Discards a single draft and its referenced photo bytes. */
    fun discard(id: String) {
        val discarded = _drafts.value.firstOrNull { it.id == id }
        val gonePhotos = (discarded?.photos.orEmpty().map { it.id } +
            discarded?.featurePhotos?.values.orEmpty().flatten().map { it.id })
        fileFor(id).delete()
        _drafts.value = _drafts.value.filterNot { it.id == id }
        // Only remove photo bytes if no surviving draft still references
        // them — photo ids are draft-local today, but keep the check for
        // forward safety.
        val stillReferenced = _drafts.value.flatMap { d ->
            d.photos.map { it.id } + d.featurePhotos.values.flatten().map { it.id }
        }.toSet()
        for (pid in gonePhotos) if (pid !in stillReferenced) removePhoto(pid)
    }

    /** Discards every draft on disk. Prefer [discard] with a specific id. */
    fun discardAll() {
        for (d in _drafts.value) fileFor(d.id).delete()
        photosDirectory.deleteRecursively()
        _drafts.value = emptyList()
    }

    private fun fileFor(id: String): File = File(draftsDirectory, "$id.json")

    // Photo bytes

    fun writePhoto(id: String, data: ByteArray) {
        photosDirectory.mkdirs()
        try {
            File(photosDirectory, "$id.jpg").writeBytes(data)
        } catch (t: Throwable) {
            Log.w("BackroadStatus", "Failed to persist draft photo $id: ${t.message}")
        }
    }

    fun readPhoto(id: String): ByteArray? {
        val f = File(photosDirectory, "$id.jpg")
        return if (f.exists()) f.readBytes() else null
    }

    fun removePhoto(id: String) {
        File(photosDirectory, "$id.jpg").delete()
    }

    /**
     * Prunes photo files not referenced by any current draft. Call after a
     * save/discard so removed photos don't linger on disk. The union is
     * taken across every draft: a photo id is kept if *any* draft uses it.
     */
    fun pruneOrphanPhotos(extraKeep: Set<String> = emptySet()) {
        val contents = photosDirectory.listFiles() ?: return
        val referenced = _drafts.value.flatMap { d ->
            d.photos.map { it.id } + d.featurePhotos.values.flatten().map { it.id }
        }.toSet() + extraKeep
        for (f in contents) {
            val stem = f.nameWithoutExtension
            if (stem !in referenced) f.delete()
        }
    }

    internal fun photosDir(): File = photosDirectory

    companion object {
        internal val json: Json = Json {
            ignoreUnknownKeys = true
            encodeDefaults = true
            explicitNulls = false
        }

        private var instance: DraftStore? = null
        private val initMutex = Mutex()

        suspend fun shared(context: Context): DraftStore {
            instance?.let { return it }
            return initMutex.withLock {
                instance?.let { return@withLock it }
                val base = File(context.applicationContext.filesDir, "BackroadStatus")
                val store = DraftStore(
                    draftsDirectory = File(base, "Drafts"),
                    photosDirectory = File(base, "DraftPhotos"),
                )
                instance = store
                store
            }
        }

        fun sharedOrNull(): DraftStore? = instance

        /**
         * Non-blocking synchronous peek at the drafts on disk. Lets the
         * composer decide on its initial render whether a same-road draft
         * exists without waiting for [shared] to resolve.
         */
        fun peekDrafts(context: Context): List<Draft> {
            val dir = File(context.applicationContext.filesDir, "BackroadStatus/Drafts")
            return loadAllFromDisk(dir)
        }

        private fun legacyDraftFile(base: File): File = File(base, "draft.json")

        /**
         * One-time migration from the legacy `BackroadStatus/draft.json`
         * slot into the per-draft directory keyed by the draft's own id.
         * If `Drafts/<id>.json` already holds a copy (unlikely) we keep
         * the newer one.
         */
        private fun migrateLegacyDraftIfNeeded(draftsDir: File) {
            val legacy = legacyDraftFile(draftsDir.parentFile ?: return)
            if (!legacy.exists()) return
            try {
                val draft = loadDraftFile(legacy)
                if (draft != null) {
                    val dest = File(draftsDir, "${draft.id}.json")
                    if (!dest.exists()) legacy.copyTo(dest, overwrite = false)
                }
            } catch (_: Throwable) {
                // Even on failure, delete below — legacy slot can't stick
                // around or we'll keep retrying migration every launch.
            }
            legacy.delete()
        }

        private fun loadAllFromDisk(dir: File): List<Draft> {
            val files = dir.listFiles { f -> f.extension == "json" } ?: return emptyList()
            return files
                .mapNotNull { loadDraftFile(it) }
                .sortedByDescending { it.updatedAt }
        }

        private fun loadDraftFile(file: File): Draft? {
            if (!file.exists()) return null
            return try {
                json.decodeFromString(Draft.serializer(), file.readText(Charsets.UTF_8))
            } catch (_: Throwable) {
                null
            }
        }
    }
}
