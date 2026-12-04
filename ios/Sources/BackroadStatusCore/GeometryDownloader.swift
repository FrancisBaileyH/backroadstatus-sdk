import Foundation

/// Streams canonical road geometry for every road inside an offline
/// region's bbox and stuffs each road into `GeometryStore` keyed by road
/// id. Single HTTP request — the server emits one NDJSON line per road.
///
/// No known total ahead of time, so `Progress` reports a running
/// `completedRoads` count and a terminal `isComplete` flag; host apps
/// show a counter or an indeterminate spinner.
///
/// Uses its own `URLSession`, not `URLSession.shared` — the host app has
/// likely pinned MLN's shared session to `httpMaximumConnectionsPerHost = 1`
/// for tile-server politeness, and we don't want the two downloaders
/// competing for the same single slot.
public final class GeometryDownloader: @unchecked Sendable {

    public struct Progress: Sendable {
        public let completedRoads: Int
        /// True on the final `onProgress` callback after the stream ends
        /// cleanly. Stays false for every intermediate update.
        public let isComplete: Bool
    }

    private let api: APIClient

    public init() {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 300
        api = APIClient(session: URLSession(configuration: cfg))
    }

    /// Streams every road in `bounds` from the server and writes each
    /// into `GeometryStore.shared`. Throws `BackroadStatusError.apiError`
    /// with status 400 if the bbox covers more than the server's area
    /// cap.
    ///
    /// `onProgress` fires on an unspecified queue after each road is
    /// stored; hop to main before updating UI.
    public func download(
        bounds: GeographicBounds,
        onProgress: @Sendable @escaping (Progress) -> Void = { _ in }
    ) async throws {
        let config = try BackroadStatus.shared.requireConfig()
        // Bulk geometry lives under `/api/integrations/v1`, so it requires
        // a valid bearer token like the rest of that namespace. Hand the
        // 401-retrying token provider through so the request can refresh
        // on a stale token.
        let tokenProvider = BackroadStatus.shared.tokenProvider(config: config)

        let store = GeometryStore.shared
        let counter = ProgressCounter()

        try await api.streamPathsGeometry(
            issuer: config.issuer,
            tokenProvider: tokenProvider,
            bounds: bounds,
        ) { road in
            store.upsert(road)
            let completed = await counter.increment()
            onProgress(Progress(completedRoads: completed, isComplete: false))
        }

        let total = await counter.total()
        onProgress(Progress(completedRoads: total, isComplete: true))
    }
}

/// Shared mutable counter the streaming callback feeds into. Actor
/// isolation keeps the increment race-free without extra locks — even
/// though the current stream is strictly sequential, keeping this
/// isolated means the structure doesn't quietly break if that changes.
private actor ProgressCounter {
    private var completed = 0

    func increment() -> Int {
        completed += 1
        return completed
    }

    func total() -> Int { completed }
}
