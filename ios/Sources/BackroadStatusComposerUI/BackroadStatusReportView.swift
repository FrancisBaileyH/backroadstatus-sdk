import SwiftUI
import BackroadStatusCore
import BackroadStatusMapKit

/// Drop-in composer for reporting a road's condition. Present this when
/// the user taps a road on your map.
///
/// The view fetches the road's geometry and features from the SDK on
/// appear (`BackroadStatus.shared.cachedRoad(id:)` first, then
/// `BackroadStatus.shared.road(id:)`), so the caller only needs the road
/// ID and a style URL.
///
/// ### Map backend
///
/// The composer is map-SDK agnostic. Pass a `map:` view builder that
/// returns your preferred adapter — e.g. `MapLibreComposerMap(binding:)`
/// from `BackroadStatusMapLibreUI`, or a Mapbox equivalent. The adapter
/// wires its native map view, creates a `MapProvider`, and hands it back
/// via `binding.onReady(_:)`.
///
/// See `BackroadStatusMapLayers` for the layer / source IDs the style
/// must include for the composer's road-focus to work.
public struct BackroadStatusReportView<Map: View>: View {
    let roadId: String
    let mapStyleURL: URL
    let mapBuilder: (ComposerMapBinding) -> Map
    let onRevert: (() -> Void)?
    /// Non-nil when the composer is being used to edit a previously
    /// submitted bulletin. The composer seeds its state from the bulletin
    /// and Submit calls `BackroadStatus.updateBulletin(...)` directly
    /// instead of going through the submission queue. Edits are
    /// online-only; the server enforces the 7-day edit window.
    let editing: Bulletin?
    /// Called once the composer has accepted the user's submission,
    /// immediately before it dismisses. Hosts can use this to show a
    /// toast / haptic / refresh their feed. Fires for completed,
    /// queued-offline, and edit-save paths.
    let onSubmit: (() -> Void)?

    public init(
        roadId: String,
        mapStyleURL: URL,
        onRevert: (() -> Void)? = nil,
        editing: Bulletin? = nil,
        onSubmit: (() -> Void)? = nil,
        @ViewBuilder map mapBuilder: @escaping (ComposerMapBinding) -> Map
    ) {
        self.roadId = roadId
        self.mapStyleURL = mapStyleURL
        self.onRevert = onRevert
        self.editing = editing
        self.onSubmit = onSubmit
        self.mapBuilder = mapBuilder
    }

    public var body: some View {
        ReportComposerView(
            roadId: roadId,
            mapStyleURL: mapStyleURL,
            onRevert: onRevert,
            editing: editing,
            onSubmit: onSubmit,
            mapBuilder: mapBuilder
        )
    }
}
