import SwiftUI
import MapLibre
import BackroadStatusMapKit
import BackroadStatusComposerUI

/// SwiftUI View that hosts an `MLNMapView`, wraps it in a
/// `MapLibreMapProvider`, and surfaces the provider to the composer via
/// `ComposerMapBinding.onReady`. Drop this into
/// `BackroadStatusReportView`'s `map:` builder when the host app uses
/// MapLibre.
///
/// ```swift
/// BackroadStatusReportView(roadId: ..., mapStyleURL: ...) { binding in
///     MapLibreComposerMap(binding: binding)
/// }
/// ```
///
/// Host apps that install extra style layers on their main map (terrain
/// contours, custom overlays, …) can pass `onStyleLoaded` to run the same
/// setup on the composer's map. The closure fires after the composer has
/// finished its own style installation, so host layers land on top of
/// the composer's base layers without race conditions.
public struct MapLibreComposerMap: View {
    public let binding: ComposerMapBinding
    public let onStyleLoaded: ((MLNMapView, MLNStyle) -> Void)?

    public init(
        binding: ComposerMapBinding,
        onStyleLoaded: ((MLNMapView, MLNStyle) -> Void)? = nil
    ) {
        self.binding = binding
        self.onStyleLoaded = onStyleLoaded
    }

    public var body: some View {
        Representable(binding: binding, onStyleLoaded: onStyleLoaded)
    }
}

private struct Representable: UIViewRepresentable {
    let binding: ComposerMapBinding
    let onStyleLoaded: ((MLNMapView, MLNStyle) -> Void)?

    func makeUIView(context: Context) -> MLNMapView {
        let mapView = MLNMapView(frame: .zero)
        mapView.minimumZoomLevel = 4
        mapView.maximumZoomLevel = 18

        // Create the provider BEFORE the style load kicks off so the
        // composer (which receives it via onReady) can register its
        // onStyleLoaded handler in time to see the first load event.
        let provider = MapLibreMapProvider(mapView: mapView)
        context.coordinator.provider = provider
        binding.onReady(provider)

        // The composer sets `provider.onStyleLoaded` synchronously inside
        // `binding.onReady` above; wrap it so the host's hook runs after
        // the composer's installation finishes. Captured strongly: the
        // composer's own handler keeps the driver alive the same way.
        if let hostHook = onStyleLoaded {
            let composerHandler = provider.onStyleLoaded
            provider.onStyleLoaded = { [weak mapView] in
                composerHandler?()
                guard let mapView, let style = mapView.style else { return }
                hostHook(mapView, style)
            }
        }

        Task { @MainActor in
            let preparedURL = await StylePreparation.prepare(originalStyleURL: binding.styleURL)
            try? await provider.loadStyle(url: preparedURL)
        }
        return mapView
    }

    func updateUIView(_ uiView: MLNMapView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        /// Strong-holds the provider so it outlives SwiftUI diffs. The
        /// provider itself holds a weak reference back to the map view.
        var provider: MapLibreMapProvider?
    }
}
