package com.backroadstatus.sdk.composer

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/**
 * User-facing state for a discovered road feature in the composer's
 * verification checklist. The "removed" concept lives as a toggle inside
 * the Changed flow ("No longer present") rather than its own top-level
 * option — mirrors the web composer.
 *
 * Submission mapping:
 *   - [unverified] → no FeatureUpdateInput emitted
 *   - [verified]   → `removed=false`, `finalType == originalType`
 *   - [changed]    → user tweaks + optional removed via companion toggle
 */
@Serializable
enum class FeatureStatus {
    @SerialName("unverified") unverified,
    @SerialName("verified") verified,
    @SerialName("changed") changed;

    val displayName: String
        get() = when (this) {
            unverified -> "Didn't See"
            verified -> "No Change"
            changed -> "Changed"
        }
}

/**
 * UI-facing dropdown choice for a discovered feature. Four entries map
 * onto the 3-case [FeatureStatus] + `featureRemoved` flag so the data
 * model doesn't have to grow a fourth case — "Not Present" is just
 * Changed-with-removed-true.
 */
enum class FeaturePickerOption {
    didntSee,
    noChange,
    changed,
    notPresent;

    val displayName: String
        get() = when (this) {
            didntSee -> "Didn't See"
            noChange -> "No Change"
            changed -> "Changed"
            notPresent -> "Not Present"
        }

    /** Resolves this dropdown pick into the stored `(status, removed)` pair. */
    val storage: Pair<FeatureStatus, Boolean>
        get() = when (this) {
            didntSee -> FeatureStatus.unverified to false
            noChange -> FeatureStatus.verified to false
            changed -> FeatureStatus.changed to false
            notPresent -> FeatureStatus.changed to true
        }

    companion object {
        /**
         * Derives the user's current dropdown selection from the stored
         * `(status, removed)` pair. Changed + removed = Not Present;
         * anything else maps 1:1 off `status`.
         */
        fun from(status: FeatureStatus, removed: Boolean): FeaturePickerOption = when (status) {
            FeatureStatus.unverified -> didntSee
            FeatureStatus.verified -> noChange
            FeatureStatus.changed -> if (removed) notPresent else changed
        }
    }
}

/**
 * Which `PathFeatureType` values a user can pick when transitioning the
 * given feature type with the "Changed" status. Mirrors `optionsFor(type)`
 * in feature-updates.js. Returns null for types that can only receive
 * comment updates (impasses, warnings, bypasses, hydropower stations, etc.).
 */
object FeatureTransition {
    data class TypeOption(val rawValue: String, val displayName: String)

    fun options(type: String): List<TypeOption>? = when (type) {
        "OPEN_GATE", "LOCKED_GATE", "POTENTIAL_GATE" -> listOf(
            TypeOption("OPEN_GATE", "Open"),
            TypeOption("LOCKED_GATE", "Locked"),
        )
        "BRIDGE_IN", "BRIDGE_OUT", "FOOT_BRIDGE", "BRIDGE_UNKNOWN" -> listOf(
            TypeOption("BRIDGE_IN", "Bridge In"),
            TypeOption("BRIDGE_OUT", "Bridge Out"),
            TypeOption("FOOT_BRIDGE", "Foot Bridge"),
        )
        else -> null
    }
}
