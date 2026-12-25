package com.backroadstatus.sdk.core

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

/** Canonical road geometry + associated features + per-segment conditions. */
@Serializable
data class RoadDetail(
    val id: String,
    val name: String,
    /**
     * `[lon, lat]` pairs along the road from start to end. Condition segments
     * are concatenated with seam-dedupe so this stays a single ordered path.
     */
    val coordinates: List<List<Double>>,
    /** Road features (gates, bridges, washouts, etc.) attached to this road. */
    val features: List<RoadFeatureDetail> = emptyList(),
    /**
     * Current condition points along the road in order. Each entry's `point`
     * is a coord in [coordinates]; the condition applies to the segment
     * leading into that point.
     */
    val conditions: List<RoadConditionPoint> = emptyList(),
    // Defaults let entries cached by an older SDK still deserialize after upgrade.
    val aliases: List<String> = emptyList(),
    val location: String? = null,
    val region: String? = null,
    /** Permit holder / operator of record, when published by the server. */
    val owner: String? = null,
    /** Markdown-safe free-form description. Field name matches the API. */
    val roadDescription: String? = null,
    /** Road length in metres. 0 when absent. */
    val lengthMeters: Double = 0.0,
    /** Epoch ms of the most recent condition report; `0` means none. */
    val lastConditionUpdateMillis: Long = 0,
    val notices: List<RoadNotice> = emptyList(),
    /**
     * Condition segments in road order. Server-authoritative shape — the
     * per-coord [conditions] above are derived from the MultiLineString
     * sub-lines and preserved for composer compatibility.
     */
    val conditionSegments: List<RoadConditionSegment> = emptyList(),
)

@Serializable
data class RoadNotice(
    val title: String,
    val message: String,
    /** Wire enum: `WARNING`, `INFO`. Plain string for forward-compat. */
    val type: String,
    /** Wire enum: `GENERAL`, `DEACTIVATION`, `CLOSURE`, `ACCESS_CHANGE`. */
    val category: String,
)

@Serializable
data class RoadConditionSegment(
    /** Wire enum name (see [Condition]). */
    val condition: String,
    val startMeters: Double,
    val endMeters: Double,
    /** Epoch ms of the most recent report that produced this segment. */
    val lastUpdatedAtMillis: Long,
)

@Serializable
data class RoadConditionPoint(
    /** `[lon, lat]`. Matches a coord in the owning [RoadDetail.coordinates]. */
    val point: List<Double>,
    /**
     * Server's `PathCondition` enum name ("NOMINAL", "DEGRADED", …). Stored
     * as a plain `String` so Core doesn't drag the UI's [Condition] enum in;
     * callers map via [Condition.fromWire] when needed.
     */
    val condition: String,
)

@Serializable
data class RoadFeatureDetail(
    val id: String,
    /** Server's `PathFeatureType` enum name ("GATE", "BRIDGE", "WASHOUT", …). */
    val type: String,
    /** Human-readable name ("Gate", "Bridge"). */
    val displayName: String,
    val description: String? = null,
    /** `[lon, lat]`. */
    val position: List<Double>,
    /**
     * Photos attached to the feature. First entry is the one promoted
     * from the latest bulletin's featureUpdate; up to 3 total.
     */
    val photos: List<BulletinPhoto> = emptyList(),
)

@Serializable
data class DraftPhoto(
    val reference: String,
    /** Optional `[lon, lat]` read from the image's EXIF data if present. */
    val location: List<Double>? = null,
)

@Serializable
data class Bulletin(
    val id: String,
    val pathId: String,
    val pathName: String,
    val comment: String,
    val bulletinDate: Long,
    val lastModifiedDate: Long,
    val createdDate: Long,
    val ownerId: String,
    val ownerName: String,
    val ownerVerified: Boolean = false,
    val replyCount: Long,
    val distanceMeters: Double? = null,
    val conditionRatings: List<BulletinConditionRating> = emptyList(),
    val photos: List<BulletinPhoto> = emptyList(),
    val vehicles: List<BulletinVehicle> = emptyList(),
    /**
     * Feature-state deltas the author submitted alongside this bulletin.
     * The server stores verified/changed/removed/created rows so the
     * composer can reconstruct the author's intent when editing.
     */
    val featureUpdates: List<BulletinFeatureUpdate> = emptyList(),
)

/**
 * One row in `Bulletin.featureUpdates`. Mirrors the server's response
 * shape for `/bulletins/{id}`'s `featureUpdates` entries:
 *  - `created = true` → the author added this feature at submit time.
 *    [featureId] is the newly-created feature id.
 *  - `removed = true` → the author marked the existing feature as gone.
 *  - `finalType != previousType` → author re-typed the feature.
 *  - otherwise → a plain verified / commented check-in.
 */
@Serializable
data class BulletinFeatureUpdate(
    val featureId: String? = null,
    val finalType: String,
    val previousType: String? = null,
    val previousDescription: String? = null,
    val position: List<Double>? = null,
    val distanceMeters: Double? = null,
    val comment: String? = null,
    val removed: Boolean = false,
    val created: Boolean = false,
    /**
     * Photos the user attached to this feature update. Up to 3. Shape
     * mirrors [BulletinPhoto] — reference + thumbnail + caption, with
     * an optional EXIF location. Empty when the user didn't attach any.
     */
    val photos: List<BulletinPhoto> = emptyList(),
)

/**
 * Body for `PUT /bulletins/{id}`. Shape matches the server's edit
 * endpoint — identical to [CreateBulletinInput] minus `pathId` (which
 * isn't movable) and `clientSubmissionId` (edits don't idempotency-key).
 */
@Serializable
data class UpdateBulletinInput(
    val reportDate: String,
    val description: String,
    var photos: List<PhotoInput> = emptyList(),
    val conditionRatings: List<ConditionRatingInput> = emptyList(),
    val vehicles: List<VehicleInput> = emptyList(),
    val featureUpdates: List<FeatureUpdateInput> = emptyList(),
) {
    companion object {
        operator fun invoke(
            reportDate: Date = Date(),
            description: String,
            photos: List<PhotoInput> = emptyList(),
            conditionRatings: List<ConditionRatingInput> = emptyList(),
            vehicles: List<VehicleInput> = emptyList(),
            featureUpdates: List<FeatureUpdateInput> = emptyList(),
        ): UpdateBulletinInput = UpdateBulletinInput(
            reportDate = CreateBulletinInput.formatReportDate(reportDate),
            description = description,
            photos = photos,
            conditionRatings = conditionRatings,
            vehicles = vehicles,
            featureUpdates = featureUpdates,
        )
    }
}

@Serializable
data class BulletinPage(
    val items: List<Bulletin> = emptyList(),
    val page: Int,
    val pageSize: Int,
    val totalItems: Long,
    val totalPages: Int,
) {
    val hasMore: Boolean get() = page + 1 < totalPages
}

@Serializable
data class BulletinConditionRating(
    val point: List<Double>,
    val condition: String,
    /**
     * Distance along the road where the condition segment this entry
     * anchors begins, in metres. Optional on the wire so older server
     * versions that don't yet return the field decode without failure.
     */
    val startMeters: Double? = null,
    /**
     * Distance along the road where the condition segment ends. Null on
     * servers that don't expose per-segment distances.
     */
    val endMeters: Double? = null,
)

@Serializable
data class BulletinPhoto(
    val reference: String,
    val thumbnailReference: String,
    val caption: String,
    /**
     * `[lon, lat]` the server extracted from the photo's EXIF. Null when
     * the photo had no GPS fix. The controller flattens the underlying
     * `metadata.location` object into this field before responding.
     */
    val location: List<Double>? = null,
)

@Serializable
data class BulletinVehicle(
    val category: String,
    val name: String? = null,
    val description: String? = null,
)

@Serializable
data class PhotoInput(
    val reference: String,
    val caption: String,
)

@Serializable
data class ConditionRatingInput(
    val point: List<Double>,
    val condition: String,
)

@Serializable
data class VehicleInput(
    val category: String,
    val name: String? = null,
    val description: String? = null,
)

@Serializable
data class FeatureUpdateInput(
    val featureId: String? = null,
    val finalType: String,
    val comment: String? = null,
    val removed: Boolean = false,
    val created: Boolean = false,
    val position: List<Double>? = null,
    /**
     * Photos to attach to this feature update, up to 3. Each reference
     * must have been returned by `POST /draft/upload`. Encoded only when
     * non-null so older servers that don't understand the field aren't
     * forced to parse an empty array.
     */
    val photos: List<PhotoInput>? = null,
    /**
     * Composer-local routing key used by [SubmissionQueue] stage-2 to
     * attach uploaded photos to the correct feature update. Never
     * reaches the wire — [kotlinx.serialization.Transient] keeps it out
     * of the JSON — but the queue snapshots it in a parallel array on
     * disk so it survives an app relaunch mid-submission.
     */
    @kotlinx.serialization.Transient
    val clientFeatureKey: String? = null,
)

/**
 * The request body for `POST /bulletins`. `photos` is `var`-ish — the
 * submission queue fills it in after uploading pending photo bytes, so a
 * submission that was offline on Submit reaches `createBulletin` with an
 * initially-empty photos list and gets it populated once references land.
 */
@Serializable
data class CreateBulletinInput(
    val pathId: String,
    /** `yyyy-MM-dd` in the device's local timezone. */
    val reportDate: String,
    val description: String,
    var photos: List<PhotoInput> = emptyList(),
    val conditionRatings: List<ConditionRatingInput> = emptyList(),
    val vehicles: List<VehicleInput> = emptyList(),
    val featureUpdates: List<FeatureUpdateInput> = emptyList(),
    /**
     * Idempotency key — the server dedupes `(ownerId, clientSubmissionId)`
     * so retries from an offline queue never create duplicate bulletins.
     */
    val clientSubmissionId: String = UUID.randomUUID().toString(),
) {
    companion object {
        fun formatReportDate(date: Date = Date()): String {
            val fmt = SimpleDateFormat("yyyy-MM-dd", Locale.US)
            // Use the device's local time zone so that a date picked as
            // "today" formats to the same calendar day the user sees.
            fmt.timeZone = TimeZone.getDefault()
            return fmt.format(date)
        }

        /** Convenience factory that formats `reportDate` from a [Date]. */
        operator fun invoke(
            pathId: String,
            reportDate: Date = Date(),
            description: String,
            photos: List<PhotoInput> = emptyList(),
            conditionRatings: List<ConditionRatingInput> = emptyList(),
            vehicles: List<VehicleInput> = emptyList(),
            featureUpdates: List<FeatureUpdateInput> = emptyList(),
            clientSubmissionId: String = UUID.randomUUID().toString(),
        ): CreateBulletinInput = CreateBulletinInput(
            pathId = pathId,
            reportDate = formatReportDate(reportDate),
            description = description,
            photos = photos,
            conditionRatings = conditionRatings,
            vehicles = vehicles,
            featureUpdates = featureUpdates,
            clientSubmissionId = clientSubmissionId,
        )
    }
}

@Serializable
data class MeResponse(
    val id: String,
    val email: String,
    val name: String,
)

/**
 * Public profile for a BackroadStatus user. Mirrors `GET /profile/{id}` and
 * carries no email — use [MeResponse] via `me()` if you need the caller's
 * email. Badges and achievements stay as plain strings so new server-side
 * values don't break decoding.
 */
@Serializable
data class Profile(
    val id: String,
    val name: String,
    val location: String? = null,
    /** Join date as a Unix epoch in milliseconds. */
    val memberSince: Long,
    val verified: Boolean,
    /** e.g. `SITE_ADMIN`, `SITE_MAINTAINER`. Empty for users with no elevated role. */
    val badges: List<String> = emptyList(),
    /** e.g. `TOP_CONTRIBUTOR`. Empty for users with none earned. */
    val achievements: List<String> = emptyList(),
    val contributions: ProfileContributions,
    val vehicles: List<ProfileVehicle> = emptyList(),
)

@Serializable
data class ProfileContributions(
    val bulletinCount: Long,
    val photoCount: Long,
    /** Contribution score: `6 × bulletinCount + 2 × photoCount`. */
    val totalPoints: Long,
)

@Serializable
data class ProfileVehicle(
    val name: String,
    /**
     * [VehicleCategory] wire name ("SUV", "TRUCK", …). Kept as plain
     * `String` for forward-compat with new server-side categories; map via
     * `VehicleCategory.valueOf(...)` when you need the typed form.
     */
    val category: String,
    val description: String? = null,
    val photoUrl: String? = null,
)
