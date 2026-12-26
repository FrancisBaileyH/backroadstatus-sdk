import Foundation
import UIKit
import BackroadStatusCore
import BackroadStatusMapKit

/// Owns the composer's map-driving logic: installs overlay layers,
/// diff-pushes slider / feature markers, and fits the viewport to the
/// focused road. Entirely vendor-neutral — everything flows through
/// the active `MapProvider`.
///
/// `ReportComposerView` holds a `ComposerMapDriver` as a `@StateObject`,
/// hands `driver.attach(provider:)` to the adapter via
/// `ComposerMapBinding.onReady`, and calls `driver.update*` when its
/// SwiftUI state changes.
///
/// Geometry no longer comes from tile-stitching — the composer pulls
/// canonical coords from `GeometryStore` (pre-downloaded with the offline
/// pack) or the live API. This driver's only job is rendering what the
/// composer hands it.
@MainActor
public final class ComposerMapDriver: ObservableObject {

    // MARK: - State mirrored from the composer

    private weak var provider: MapProvider?
    private var pathId: String = ""

    private var lastKnownCoords: [[Double]] = []
    private var lastKnownConditions: [RoadConditionPoint] = []
    private var pendingSliderMarkers: [SliderMarker] = []
    private var pendingFeatureMarkers: [PlacedFeatureMarker] = []

    private var installedAnnotationIds: Set<String> = []
    private var annotationSignatures: [String: Int] = [:]

    private var lastFittedCoordCount: Int = 0
    private var styleAttached = false
    /// Tracks whether we have already captured a pre-exclusion snapshot of
    /// the host style's condition-layer filters for the current `pathId`.
    /// Guards against a second `attach` / `installLayersAndReplay` pass
    /// overwriting the snapshot with an already-excluded filter — which
    /// would make the restore on `detach` leave the focused road hidden.
    private var hasExcludedFocusedPath = false

    /// Padding applied when fitting the camera to the focused road's
    /// bounds. Hosts can set a bottom inset equal to any overlay (e.g.
    /// a detail sheet) so the road lands in the visible portion of the
    /// map rather than being hidden behind the overlay.
    public var fitPadding: MapEdgeInsets = .all(30)

    /// When false, the driver never auto-fits the camera on coordinate
    /// updates — callers can trigger it explicitly via
    /// ``fitToFocusedRoad()``. The composer relies on auto-fit (first
    /// render = fit); the main-app focus flow disables it so an incidental
    /// tap doesn't fling the user away from their current zoom.
    public var autoFit: Bool = true

    /// Host-supplied style layer id to insert the focused-path overlay
    /// below. Lets the host slot the overlay just above its tile road
    /// layers so POI/place symbols that sit above the roads keep rendering
    /// on top of the focused road. When nil (or the layer isn't present),
    /// the driver falls back to inserting below the SDK's feature circle /
    /// icon layers.
    public var focusedPathInsertBelowLayer: String?

    public init() {}

    // MARK: - Lifecycle

    /// Called by the adapter (via `ComposerMapBinding.onReady`) once the
    /// `MapProvider` is drivable. Registers the style-load handler,
    /// installs overlay layers if the style is already ready, and
    /// replays any state that was pushed in before attach.
    ///
    /// Safe to call repeatedly on the same provider with a new `pathId`
    /// — used by the main app map to swap the focused road when the user
    /// taps a different road without dismissing the detail sheet first.
    /// On a path switch, the previous path is re-included (its tile
    /// rendering restored) before the new one is excluded.
    public func attach(provider: MapProvider, pathId: String) {
        let switchingPath = (self.provider === provider) && !self.pathId.isEmpty && self.pathId != pathId
        if switchingPath, let existing = self.provider {
            ComposerMapLayers.includeFocusedPath(provider: existing)
            hasExcludedFocusedPath = false
        }

        self.provider = provider
        self.pathId = pathId
        // Switching paths needs a fresh fit on the next coord push.
        if switchingPath {
            lastFittedCoordCount = 0
        }

        provider.onStyleLoaded = { [weak self] in
            self?.installLayersAndReplay()
        }

        if provider.isStyleReady {
            installLayersAndReplay()
        }
    }

    /// Clears the focused-road overlay, wipes distance markers, and
    /// restores the tile-rendered version of the focused road. Call this
    /// when the detail view dismisses and the main map should resume its
    /// normal rendering.
    public func detach() {
        guard let provider else { return }
        ComposerMapLayers.updateGeometryOverlay(provider: provider, coords: [], conditions: [])
        ComposerMapLayers.updateDistanceMarkers(provider: provider, coords: [])
        ComposerMapLayers.includeFocusedPath(provider: provider)
        // Slider / feature markers belong to the composer form; the
        // detail view doesn't use them, so there's nothing to clean up
        // on this path. Reset anyway to keep detach idempotent.
        for id in installedAnnotationIds {
            provider.removeAnnotation(id: id)
        }
        installedAnnotationIds.removeAll()
        annotationSignatures.removeAll()

        pathId = ""
        lastKnownCoords = []
        lastKnownConditions = []
        lastFittedCoordCount = 0
        hasExcludedFocusedPath = false
        styleAttached = false
        provider.onStyleLoaded = nil
        self.provider = nil
    }

    private func installLayersAndReplay() {
        guard let provider else { return }
        BackroadStatusMapLayers.applyCanonicalConditionColors(provider: provider)
        if !hasExcludedFocusedPath, !pathId.isEmpty {
            ComposerMapLayers.excludeFocusedPath(provider: provider, pathId: pathId)
            hasExcludedFocusedPath = true
        }
        ComposerMapLayers.installGeometryOverlay(provider: provider, insertBelow: focusedPathInsertBelowLayer)
        ComposerMapLayers.installDistanceMarkerLayer(provider: provider)
        styleAttached = true

        // Replay whatever state arrived before the style was ready.
        pushOverlay()
        syncSliderMarkers(pendingSliderMarkers)
        syncCreatedFeatureMarkers(pendingFeatureMarkers)

        // If geometry already arrived (cache hit before style loaded),
        // fit to it. Otherwise wait for the composer's onChange to drive
        // the fit once GeometryStore / the API returns coords.
        if autoFit, lastKnownCoords.count >= 2 {
            fitToCoordinates(lastKnownCoords)
            lastFittedCoordCount = lastKnownCoords.count
        }
    }

    // MARK: - Input updates

    public func updateCoordinates(_ coords: [[Double]], conditions: [RoadConditionPoint]) {
        lastKnownCoords = coords
        lastKnownConditions = conditions
        pushOverlay()

        guard autoFit, coords.count > lastFittedCoordCount, coords.count >= 2 else { return }
        lastFittedCoordCount = coords.count
        fitToCoordinates(coords)
    }

    /// Fits the camera to the current focused road using `fitPadding`.
    /// No-op until coordinates have arrived. Hosts call this from a
    /// "Zoom to Road" affordance when `autoFit` is disabled.
    public func fitToFocusedRoad() {
        guard lastKnownCoords.count >= 2 else { return }
        fitToCoordinates(lastKnownCoords)
    }

    public func updateSliderMarkers(_ markers: [SliderMarker]) {
        pendingSliderMarkers = markers
        syncSliderMarkers(markers)
    }

    public func updateCreatedFeatureMarkers(_ markers: [PlacedFeatureMarker]) {
        pendingFeatureMarkers = markers
        syncCreatedFeatureMarkers(markers)
    }

    // MARK: - Overlay pushing

    private func pushOverlay() {
        guard let provider, styleAttached else { return }
        ComposerMapLayers.updateGeometryOverlay(provider: provider, coords: lastKnownCoords, conditions: lastKnownConditions)
        ComposerMapLayers.updateDistanceMarkers(provider: provider, coords: lastKnownCoords)
    }

    private func fitToCoordinates(_ coords: [[Double]]) {
        guard let provider else { return }
        let converted = coords.map { Coordinate(lonLat: $0) }
        guard let bounds = BoundingBox.fitting(converted) else { return }
        provider.fit(bounds: bounds, padding: fitPadding, animated: true)
    }

    // MARK: - Slider markers (image-rasterized annotations)

    /// Hashes the visual signature of a slider marker so position-only
    /// changes can `moveAnnotation(id:to:)` instead of re-rasterizing.
    private func sliderSignature(_ marker: SliderMarker) -> Int {
        var hasher = Hasher()
        hasher.combine("slider")
        hasher.combine(marker.color.cgColor.components ?? [])
        return hasher.finalize()
    }

    private func syncSliderMarkers(_ markers: [SliderMarker]) {
        guard let provider, styleAttached else { return }

        let incoming = Set(markers.map(\.id))
        for id in installedAnnotationIds.subtracting(incoming) where annotationSignatures[id] != nil {
            if id.hasPrefix(Self.sliderPrefix) {
                provider.removeAnnotation(id: id)
                installedAnnotationIds.remove(id)
                annotationSignatures.removeValue(forKey: id)
            }
        }

        for marker in markers {
            let id = Self.sliderPrefix + marker.id
            let sig = sliderSignature(marker)
            if installedAnnotationIds.contains(id), annotationSignatures[id] == sig {
                provider.moveAnnotation(id: id, to: Coordinate(lonLat: marker.position))
                continue
            }
            let annotation = Annotation(
                id: id,
                coordinate: Coordinate(lonLat: marker.position),
                image: MarkerRasterizer.sliderDot(color: marker.color),
                anchor: CGPoint(x: 0.5, y: 0.5),
                zPriority: 10
            )
            provider.addAnnotation(annotation)
            installedAnnotationIds.insert(id)
            annotationSignatures[id] = sig
        }
    }

    // MARK: - Created-feature markers

    private func featureSignature(_ marker: PlacedFeatureMarker) -> Int {
        var hasher = Hasher()
        hasher.combine("feature")
        hasher.combine(marker.typeName)
        return hasher.finalize()
    }

    private func syncCreatedFeatureMarkers(_ markers: [PlacedFeatureMarker]) {
        guard let provider, styleAttached else { return }

        let incoming = Set(markers.map(\.id))
        for id in installedAnnotationIds.subtracting(incoming.map { Self.featurePrefix + $0 }) {
            if id.hasPrefix(Self.featurePrefix) {
                provider.removeAnnotation(id: id)
                installedAnnotationIds.remove(id)
                annotationSignatures.removeValue(forKey: id)
            }
        }

        for marker in markers {
            let id = Self.featurePrefix + marker.id
            let sig = featureSignature(marker)
            if installedAnnotationIds.contains(id), annotationSignatures[id] == sig {
                provider.moveAnnotation(id: id, to: Coordinate(lonLat: marker.position))
                continue
            }
            let image = MarkerRasterizer.featureIcon(typeName: marker.typeName)
            let annotation = Annotation(
                id: id,
                coordinate: Coordinate(lonLat: marker.position),
                image: image,
                anchor: CGPoint(x: 0.5, y: 0.5),
                zPriority: 20
            )
            provider.addAnnotation(annotation)
            installedAnnotationIds.insert(id)
            annotationSignatures[id] = sig
        }
    }

    // MARK: - Shared constants

    private static let sliderPrefix = "slider:"
    private static let featurePrefix = "feature:"
}
