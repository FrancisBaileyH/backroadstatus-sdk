package com.backroadstatus.sdk.composer

import com.backroadstatus.sdk.core.RoadConditionPoint
import com.backroadstatus.sdk.mapkit.MapProvider

/**
 * Public facade over [ComposerMapLayers] for hosts that want to render the
 * focused-road overlay (colored geometry + distance markers) on their own
 * map — for example, the Android app's main map behind the path-detail
 * sheet.
 *
 * The underlying layer code lives in [ComposerMapLayers] (which is
 * `internal` to keep the composer's full Style-Spec surface private). This
 * facade exposes just the bits a non-composer caller needs: install once,
 * update coordinates + distance markers, clear on dismiss.
 */
object FocusOverlay {

    /**
     * Install the overlay's source + line / symbol layers on [provider].
     * Call once after the style is ready; subsequent calls are no-ops for
     * sources/layers that already exist.
     *
     * NOTE: unlike the composer's full setup, this does not hide the
     * tile-rendered version of the road — host maps that still show the
     * base condition tiles will render both the tile stroke and this
     * overlay. That's intentional for the detail-sheet use case where the
     * overlay is a highlight, not a replacement.
     *
     * [focusedPathInsertBelowLayer] lets the host slot the overlay just
     * above its tile road layers so POI / place symbols above the roads
     * keep rendering on top of the focused road. Nil falls back to the
     * SDK's default (feature-circle / icon anchors).
     */
    fun install(provider: MapProvider, focusedPathInsertBelowLayer: String? = null) {
        ComposerMapLayers.installGeometryOverlay(provider, insertBelow = focusedPathInsertBelowLayer)
        ComposerMapLayers.installDistanceMarkerLayer(provider)
    }

    /**
     * Push the focused road's geometry + per-segment conditions into the
     * overlay. Pass empty lists to hide the geometry (equivalent to
     * [clear]).
     */
    fun update(
        provider: MapProvider,
        coords: List<List<Double>>,
        conditions: List<RoadConditionPoint>,
    ) {
        ComposerMapLayers.updateGeometryOverlay(provider, coords, conditions)
        ComposerMapLayers.updateDistanceMarkers(provider, coords)
    }

    /** Clear the overlay's geometry + distance markers. */
    fun clear(provider: MapProvider) {
        ComposerMapLayers.updateGeometryOverlay(provider, emptyList(), emptyList())
        ComposerMapLayers.updateDistanceMarkers(provider, emptyList())
    }
}
