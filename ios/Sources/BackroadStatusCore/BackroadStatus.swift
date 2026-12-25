import Foundation
import UIKit

/// Entry point for the BackroadStatus SDK.
///
/// Call ``configure(clientId:redirectUri:issuer:)`` once at app startup,
/// then use ``signIn(presenting:scopes:)`` to kick off OAuth and
/// ``me()`` / other API methods to read data.
public final class BackroadStatus {
    public static let shared = BackroadStatus()

    public struct Config {
        public let clientId: String
        public let redirectUri: URL
        public let issuer: URL

        public init(clientId: String, redirectUri: URL, issuer: URL) {
            self.clientId = clientId
            self.redirectUri = redirectUri
            self.issuer = issuer
        }
    }

    public static let defaultScopes = ["bulletins:read", "bulletins:write", "profile:read", "content:read", "content:write"]

    /// Testing-only knob: when true, every API call throws immediately as if the
    /// network were unreachable. Useful for validating offline fallback paths
    /// without actually airplane-moding the device.
    public static var simulateOffline: Bool = false

    private(set) var config: Config?
    let auth = Auth()
    let api = APIClient()

    private init() {}

    public static func configure(clientId: String, redirectUri: URL, issuer: URL) {
        shared.config = Config(clientId: clientId, redirectUri: redirectUri, issuer: issuer)
        shared.auth.restore()
    }

    public var isAuthenticated: Bool { auth.hasValidToken }

    public func signIn(
        presenting viewController: UIViewController,
        scopes: [String] = defaultScopes
    ) async throws {
        let config = try requireConfig()
        try await auth.signIn(presenting: viewController, config: config, scopes: scopes)
    }

    /// Convenience gate for host-app "sign in to continue" buttons. Returns
    /// immediately if the user is already signed in; otherwise finds the
    /// top-most view controller and presents the OAuth flow, awaiting its
    /// result. Rethrows anything `signIn(presenting:)` would throw — including
    /// the user-cancelled-the-OAuth-sheet case — so callers can distinguish
    /// "user bailed, don't proceed" from a happy path.
    ///
    /// Use this at action-trigger points (e.g. a "Create Report" tap) rather
    /// than at view-open time: it lets unauthenticated users browse the
    /// surrounding UI and only prompts them when they try to do something
    /// that actually needs an identity.
    @MainActor
    public func ensureAuthenticated(scopes: [String] = defaultScopes) async throws {
        if isAuthenticated { return }
        guard let presenter = Self.topmostPresentingViewController() else {
            throw BackroadStatusError.notAuthenticated
        }
        try await signIn(presenting: presenter, scopes: scopes)
    }

    /// Top-most view controller the SDK uses as a presenting anchor (OAuth
    /// sign-in, the auth-gated report composer, etc.). Exposed so other
    /// SDK modules (e.g. `BackroadStatusComposerUI`) can reuse the same
    /// traversal, and host apps can grab a presenter from a SwiftUI
    /// context that doesn't easily expose one.
    @MainActor
    public static func topmostPresentingViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .first { $0.activationState == .foregroundActive } as? UIWindowScene
        let window = scene?.windows.first { $0.isKeyWindow }
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }

    public func signOut() {
        auth.signOut()
    }

    /// Push local mutations + pull server-side changes since the given cursor.
    /// See USER_CONTENT_SYNC.md. All writes to user content flow through this.
    public func syncContent(_ body: ContentSyncRequest) async throws -> ContentSyncResponse {
        let config = try requireConfig()
        return try await api.syncContent(tokenProvider: tokenProvider(config: config), issuer: config.issuer, body: body)
    }

    /// Full ContentItem (with feature geometry) by id. Used by detail views
    /// when the cached row is stale or missing.
    public func contentGeometry(id: String) async throws -> ContentItemDTO {
        let config = try requireConfig()
        return try await api.fetchContentGeometry(tokenProvider: tokenProvider(config: config), issuer: config.issuer, id: id)
    }

    public func me() async throws -> MeResponse {
        let config = try requireConfig()
        return try await api.me(tokenProvider: tokenProvider(config: config), issuer: config.issuer)
    }

    /// Public profile for the user with the given id: display name, location,
    /// join date, vehicles, contribution totals, achievements, and badges.
    /// Email is not included — use ``me()`` for the caller's email.
    public func profile(id: String) async throws -> Profile {
        let config = try requireConfig()
        return try await api.profile(tokenProvider: tokenProvider(config: config), issuer: config.issuer, id: id)
    }

    public func createBulletin(_ input: CreateBulletinInput) async throws -> Bulletin {
        let config = try requireConfig()
        return try await api.createBulletin(tokenProvider: tokenProvider(config: config), issuer: config.issuer, input: input)
    }

    /// Updates an existing bulletin by id. Online-only: callers should
    /// gate presentation on `SubmissionQueue.shared.isNetworkAvailable`
    /// and surface any thrown error inline — there is no retry queue for
    /// edits. The server enforces ownership + the 7-day edit window.
    public func updateBulletin(id: String, input: CreateBulletinInput) async throws -> Bulletin {
        let config = try requireConfig()
        return try await api.updateBulletin(tokenProvider: tokenProvider(config: config), issuer: config.issuer, id: id, input: input)
    }

    /// Deletes an existing bulletin by id. Online-only (no retry queue).
    /// Server enforces ownership + the 48-hour delete window.
    public func deleteBulletin(id: String) async throws {
        let config = try requireConfig()
        try await api.deleteBulletin(tokenProvider: tokenProvider(config: config), issuer: config.issuer, id: id)
    }

    /// Fetches full road geometry for a path. The composer uses this as the
    /// primary source and falls back to tile-based stitching if this throws.
    public func road(id: String) async throws -> RoadDetail {
        let config = try requireConfig()
        return try await api.road(tokenProvider: tokenProvider(config: config), issuer: config.issuer, id: id)
    }

    /// One page of bulletins for the given road, newest first. Server clamps
    /// `pageSize` to [1, 100] and `page` to >= 0; defaults mirror the server
    /// (`pageSize: 20`). Not cached offline — call sites should surface the
    /// resulting error when the network is unreachable.
    public func bulletinsForPath(id: String, page: Int = 0, pageSize: Int = 20) async throws -> BulletinPage {
        let config = try requireConfig()
        return try await api.bulletinsForPath(
            tokenProvider: tokenProvider(config: config),
            issuer: config.issuer,
            pathId: id,
            page: page,
            pageSize: pageSize
        )
    }

    /// Global recent-bulletins feed across all roads, newest first. Mirrors
    /// the server's `/bulletins/feed` endpoint used by the web home page.
    /// Not cached offline — the recent view is intended for live use.
    public func bulletinsFeed(page: Int = 0, pageSize: Int = 20) async throws -> BulletinPage {
        let config = try requireConfig()
        return try await api.bulletinsFeed(
            tokenProvider: tokenProvider(config: config),
            issuer: config.issuer,
            page: page,
            pageSize: pageSize
        )
    }

    /// Captures `auth` and `config` in a closure the API layer invokes to
    /// fetch a bearer token — once at the start of each request, and again
    /// (with `forceRefresh: true`) only when the first attempt comes back
    /// 401. See ``APIClient.fetchWithAuthRetry`` for the retry contract.
    func tokenProvider(config: Config) -> TokenProvider {
        { [auth] forceRefresh in
            try await auth.accessToken(config: config, forceRefresh: forceRefresh)
        }
    }

    /// Canonical geometry for `id` out of the offline cache, if the host
    /// app pre-downloaded the containing region via `downloadGeometry(bounds:)`.
    /// Non-blocking, synchronous — safe to call before falling back to `road(id:)`.
    public func cachedRoad(id: String) -> RoadDetail? {
        GeometryStore.shared.road(id: id)
    }

    /// Streams canonical road geometry for every road inside `bounds`
    /// from `/api/integrations/v1/paths/geometry.ndjson` and writes each
    /// into the on-disk cache, keyed by road id, then served by
    /// ``cachedRoad(id:)`` — call this alongside your MLN offline pack
    /// download so the composer has full-resolution geometry when the
    /// user taps a road offline.
    ///
    /// The bulk endpoint returns unsimplified canonical geometry, so
    /// condition-rating points produced from cached coords match the
    /// server's record exactly — unlike anything derived from tile-rendered
    /// (DP-simplified) MVT.
    ///
    /// `onProgress` fires off the main thread; hop to main to update UI.
    public func downloadGeometry(
        bounds: GeographicBounds,
        onProgress: @Sendable @escaping (GeometryDownloader.Progress) -> Void = { _ in }
    ) async throws {
        _ = try requireConfig()
        try await GeometryDownloader().download(bounds: bounds, onProgress: onProgress)
    }

    /// Uploads raw image bytes as a draft photo. The returned `reference` is
    /// what you include in `CreateBulletinInput.photos[].reference` on submit.
    public func uploadDraftPhoto(_ data: Data, fileName: String = "photo.jpg") async throws -> DraftPhoto {
        let config = try requireConfig()
        return try await api.uploadDraftPhoto(tokenProvider: tokenProvider(config: config), issuer: config.issuer, data: data, fileName: fileName)
    }

    /// Search suggestions for `query`. Results may be places (addresses,
    /// POIs) or roads; use ``geocodePlace(id:)`` to resolve the chosen
    /// suggestion's coordinates. Host apps that want to merge in third-party
    /// geocoder results should do so above this call.
    public func searchPlaces(query: String, limit: Int = 5) async throws -> [SearchSuggestion] {
        let config = try requireConfig()
        return try await api.searchPlaces(issuer: config.issuer, query: query, limit: limit)
    }

    /// Resolves a ``SearchSuggestion/id`` into coordinates plus the raw
    /// `place_type` metadata. For roads, call ``road(id:)`` with the same
    /// id to pull full geometry.
    public func geocodePlace(id: String) async throws -> GeocodeResult {
        let config = try requireConfig()
        return try await api.geocodePlace(issuer: config.issuer, id: id)
    }

    func requireConfig() throws -> Config {
        guard let config else { throw BackroadStatusError.notConfigured }
        return config
    }
}

public struct RoadDetail: Sendable, Codable {
    public let id: String
    public let name: String
    /// `[lon, lat]` pairs along the road from start to end. Condition
    /// segments are concatenated with seam-dedupe so this stays a single
    /// ordered path.
    public let coordinates: [[Double]]
    /// Road features (gates, bridges, washouts, etc.) attached to this road.
    public let features: [RoadFeatureDetail]
    /// Current condition points along the road in order. Each entry's `point`
    /// is a coord in `coordinates`; the condition applies to the segment
    /// leading into that point. Empty for responses without per-segment
    /// condition metadata.
    public let conditions: [RoadConditionPoint]

    // Optional on decode so cached entries written by an older SDK still
    // deserialize without migration.
    public let aliases: [String]
    public let location: String?
    public let region: String?
    /// Permit holder / operator of record, when published by the server.
    public let owner: String?
    public let roadDescription: String?
    public let lengthMeters: Double
    /// Epoch ms. `0` means no condition reports have been filed.
    public let lastConditionUpdateMillis: Int64
    public let notices: [RoadNotice]
    /// Condition segments in road order. Server-authoritative shape — the
    /// per-coord `conditions` above are derived from the MultiLineString
    /// sub-lines and preserved for composer compatibility.
    public let conditionSegments: [RoadConditionSegment]

    public init(
        id: String,
        name: String,
        coordinates: [[Double]],
        features: [RoadFeatureDetail] = [],
        conditions: [RoadConditionPoint] = [],
        aliases: [String] = [],
        location: String? = nil,
        region: String? = nil,
        owner: String? = nil,
        roadDescription: String? = nil,
        lengthMeters: Double = 0,
        lastConditionUpdateMillis: Int64 = 0,
        notices: [RoadNotice] = [],
        conditionSegments: [RoadConditionSegment] = []
    ) {
        self.id = id
        self.name = name
        self.coordinates = coordinates
        self.features = features
        self.conditions = conditions
        self.aliases = aliases
        self.location = location
        self.region = region
        self.owner = owner
        self.roadDescription = roadDescription
        self.lengthMeters = lengthMeters
        self.lastConditionUpdateMillis = lastConditionUpdateMillis
        self.notices = notices
        self.conditionSegments = conditionSegments
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, coordinates, features, conditions
        case aliases, location, region, owner, roadDescription, lengthMeters
        case lastConditionUpdateMillis, notices, conditionSegments
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        coordinates = try c.decodeIfPresent([[Double]].self, forKey: .coordinates) ?? []
        features = try c.decodeIfPresent([RoadFeatureDetail].self, forKey: .features) ?? []
        conditions = try c.decodeIfPresent([RoadConditionPoint].self, forKey: .conditions) ?? []
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        location = try c.decodeIfPresent(String.self, forKey: .location)
        region = try c.decodeIfPresent(String.self, forKey: .region)
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        roadDescription = try c.decodeIfPresent(String.self, forKey: .roadDescription)
        lengthMeters = try c.decodeIfPresent(Double.self, forKey: .lengthMeters) ?? 0
        lastConditionUpdateMillis = try c.decodeIfPresent(Int64.self, forKey: .lastConditionUpdateMillis) ?? 0
        notices = try c.decodeIfPresent([RoadNotice].self, forKey: .notices) ?? []
        conditionSegments = try c.decodeIfPresent([RoadConditionSegment].self, forKey: .conditionSegments) ?? []
    }
}

public struct RoadNotice: Sendable, Equatable, Codable {
    public let title: String
    public let message: String
    /// Wire enum: `WARNING`, `INFO`. Kept as a plain string so new values
    /// don't break decoding — mirror of how `Bulletin.conditionRatings[].condition`
    /// is modeled.
    public let type: String
    /// Wire enum: `GENERAL`, `DEACTIVATION`, `CLOSURE`, `ACCESS_CHANGE`.
    public let category: String

    public init(title: String, message: String, type: String, category: String) {
        self.title = title
        self.message = message
        self.type = type
        self.category = category
    }
}

public struct RoadConditionSegment: Sendable, Equatable, Codable {
    /// Wire enum name (see ``Condition``).
    public let condition: String
    public let startMeters: Double
    public let endMeters: Double
    /// Epoch ms of the most recent report that produced this segment.
    public let lastUpdatedAtMillis: Int64

    public init(condition: String, startMeters: Double, endMeters: Double, lastUpdatedAtMillis: Int64) {
        self.condition = condition
        self.startMeters = startMeters
        self.endMeters = endMeters
        self.lastUpdatedAtMillis = lastUpdatedAtMillis
    }
}

public struct RoadConditionPoint: Sendable, Equatable, Codable {
    /// `[lon, lat]`. Matches a coord in the owning `RoadDetail.coordinates`.
    public let point: [Double]
    /// Enum name of the server's `PathCondition` ("NOMINAL", "DEGRADED", …).
    /// Kept as `String` here so core doesn't depend on the UI's `Condition`
    /// enum; callers can map via `Condition(rawValue:)` when needed.
    public let condition: String

    public init(point: [Double], condition: String) {
        self.point = point
        self.condition = condition
    }
}

public struct RoadFeatureDetail: Sendable, Identifiable, Equatable, Codable {
    public let id: String
    /// Enum name of the PathFeatureType ("GATE", "BRIDGE", "WASHOUT", …).
    public let type: String
    /// Human-readable name ("Gate", "Bridge").
    public let displayName: String
    public let description: String?
    /// `[lon, lat]`.
    public let position: [Double]
    /// Photos attached to the feature. First entry is the one promoted
    /// from the latest bulletin's featureUpdate; up to 3 total.
    public let photos: [BulletinPhoto]

    public init(id: String, type: String, displayName: String, description: String?, position: [Double], photos: [BulletinPhoto] = []) {
        self.id = id
        self.type = type
        self.displayName = displayName
        self.description = description
        self.position = position
        self.photos = photos
    }

    private enum CodingKeys: String, CodingKey {
        case id, type, displayName, description, position, photos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        type = try c.decode(String.self, forKey: .type)
        displayName = try c.decode(String.self, forKey: .displayName)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        position = try c.decode([Double].self, forKey: .position)
        photos = try c.decodeIfPresent([BulletinPhoto].self, forKey: .photos) ?? []
    }
}

public struct DraftPhoto: Decodable, Sendable {
    public let reference: String
    /// Optional `[lon, lat]` read from the image's EXIF data if present.
    public let location: [Double]?
}

public struct Bulletin: Decodable, Identifiable, Sendable {
    public let id: String
    public let pathId: String
    public let pathName: String
    public let comment: String
    public let bulletinDate: Int64
    public let lastModifiedDate: Int64
    public let createdDate: Int64
    public let ownerId: String
    public let ownerName: String
    public let ownerVerified: Bool
    public let replyCount: Int64
    public let distanceMeters: Double?
    public let conditionRatings: [BulletinConditionRating]
    public let photos: [BulletinPhoto]
    public let vehicles: [BulletinVehicle]
    /// Point features the user reported on this bulletin (new, removed,
    /// or changed). Optional on the wire so older server versions that
    /// don't yet return the field decode without failure.
    public let featureUpdates: [BulletinFeatureUpdate]

    private enum CodingKeys: String, CodingKey {
        case id, pathId, pathName, comment, bulletinDate, lastModifiedDate, createdDate
        case ownerId, ownerName, ownerVerified, replyCount, distanceMeters
        case conditionRatings, photos, vehicles, featureUpdates
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.pathId = try c.decode(String.self, forKey: .pathId)
        self.pathName = try c.decode(String.self, forKey: .pathName)
        self.comment = try c.decode(String.self, forKey: .comment)
        self.bulletinDate = try c.decode(Int64.self, forKey: .bulletinDate)
        self.lastModifiedDate = try c.decode(Int64.self, forKey: .lastModifiedDate)
        self.createdDate = try c.decode(Int64.self, forKey: .createdDate)
        self.ownerId = try c.decode(String.self, forKey: .ownerId)
        self.ownerName = try c.decode(String.self, forKey: .ownerName)
        self.ownerVerified = try c.decodeIfPresent(Bool.self, forKey: .ownerVerified) ?? false
        self.replyCount = try c.decode(Int64.self, forKey: .replyCount)
        self.distanceMeters = try c.decodeIfPresent(Double.self, forKey: .distanceMeters)
        self.conditionRatings = try c.decode([BulletinConditionRating].self, forKey: .conditionRatings)
        self.photos = try c.decode([BulletinPhoto].self, forKey: .photos)
        self.vehicles = try c.decode([BulletinVehicle].self, forKey: .vehicles)
        self.featureUpdates = try c.decodeIfPresent([BulletinFeatureUpdate].self, forKey: .featureUpdates) ?? []
    }
}

/// Point-feature report the user attached to a bulletin. Shape mirrors
/// the server's `featureUpdates[]` response — see the Reading Bulletins
/// docs. The three cases are:
///   - `created == true`  → new feature at `position`; `finalType` is the
///     type the user tagged, `previousType` echoes it.
///   - `removed == true`  → the user reported `featureId` was gone;
///     `previousType` is what was there, `finalType` echoes it.
///   - both false         → the user reported `featureId` changed;
///     `previousType → finalType`.
public struct BulletinFeatureUpdate: Decodable, Sendable {
    /// Live PathFeature id, or nil if the feature has since been deleted.
    public let featureId: String?
    /// PathFeatureType the feature was set to after this report.
    public let finalType: String
    /// PathFeatureType at the time the report was filed.
    public let previousType: String
    /// Feature description at report time, if any.
    public let previousDescription: String?
    /// `[longitude, latitude]` of the reported feature.
    public let position: [Double]
    /// Distance from road start to `position`, in metres. Nil only when
    /// the parent road has been deleted since the bulletin was posted.
    public let distanceMeters: Double?
    public let comment: String?
    public let removed: Bool
    public let created: Bool
    /// Photos the user attached to this feature update. Up to 3. Shape
    /// mirrors `BulletinPhoto` — reference + thumbnail + caption, with
    /// an optional EXIF location. Empty when the user didn't attach any.
    public let photos: [BulletinPhoto]

    private enum CodingKeys: String, CodingKey {
        case featureId, finalType, previousType, previousDescription, position
        case distanceMeters, comment, removed, created, photos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        featureId = try c.decodeIfPresent(String.self, forKey: .featureId)
        finalType = try c.decode(String.self, forKey: .finalType)
        previousType = try c.decode(String.self, forKey: .previousType)
        previousDescription = try c.decodeIfPresent(String.self, forKey: .previousDescription)
        position = try c.decode([Double].self, forKey: .position)
        distanceMeters = try c.decodeIfPresent(Double.self, forKey: .distanceMeters)
        comment = try c.decodeIfPresent(String.self, forKey: .comment)
        removed = try c.decodeIfPresent(Bool.self, forKey: .removed) ?? false
        created = try c.decodeIfPresent(Bool.self, forKey: .created) ?? false
        photos = try c.decodeIfPresent([BulletinPhoto].self, forKey: .photos) ?? []
    }
}

public struct BulletinPage: Decodable, Sendable {
    public let items: [Bulletin]
    public let page: Int
    public let pageSize: Int
    public let totalItems: Int64
    public let totalPages: Int

    public var hasMore: Bool { page + 1 < totalPages }
}

public struct BulletinConditionRating: Decodable, Sendable {
    /// `[lon, lat]`.
    public let point: [Double]
    /// Enum name of the server's `PathCondition` ("NOMINAL", "DEGRADED", …).
    public let condition: String
    /// Distance along the road where the condition segment this entry
    /// anchors begins, in metres. Optional on the wire so older server
    /// versions that don't yet return the field decode without failure.
    public let startMeters: Double?
    /// Distance along the road where the condition segment ends. Nil on
    /// servers that don't expose per-segment distances.
    public let endMeters: Double?
}

public struct BulletinPhoto: Codable, Sendable, Equatable {
    public let reference: String
    public let thumbnailReference: String
    public let caption: String
    /// `[lon, lat]` the server extracted from the photo's EXIF. Nil when
    /// the photo had no GPS fix. The controller flattens the underlying
    /// `metadata.location` object into this field before responding.
    public let location: [Double]?

    public init(reference: String, thumbnailReference: String, caption: String, location: [Double]? = nil) {
        self.reference = reference
        self.thumbnailReference = thumbnailReference
        self.caption = caption
        self.location = location
    }
}

public struct BulletinVehicle: Decodable, Sendable {
    public let category: String
    public let name: String?
    public let description: String?
}

public struct CreateBulletinInput: Codable, Sendable {
    public let pathId: String
    public let reportDate: String
    public let description: String
    /// Photos attached to the bulletin. `var` so the submission queue can
    /// fill this in after uploading pending photo bytes — a submission
    /// that was offline on Submit will reach `createBulletin` with an
    /// initially-empty photos array and have it populated once the queue
    /// has gotten references for each one.
    public var photos: [PhotoInput]
    public let conditionRatings: [ConditionRatingInput]
    public let vehicles: [VehicleInput]
    /// `var` so the submission queue can fill in resolved photo
    /// references on individual entries' `photos` arrays after a
    /// staged offline upload — same reasoning as `photos` above.
    public var featureUpdates: [FeatureUpdateInput]
    /// Idempotency key — the server dedupes `(ownerId, clientSubmissionId)`
    /// so retries from an offline queue never create duplicate bulletins.
    /// Defaults to a freshly-minted UUID per submission; override only when
    /// you're explicitly resuming a previously-queued submission.
    public let clientSubmissionId: String

    public init(
        pathId: String,
        reportDate: Date = Date(),
        description: String,
        photos: [PhotoInput] = [],
        conditionRatings: [ConditionRatingInput] = [],
        vehicles: [VehicleInput] = [],
        featureUpdates: [FeatureUpdateInput] = [],
        clientSubmissionId: String = UUID().uuidString
    ) {
        self.pathId = pathId
        self.reportDate = Self.isoDateFormatter.string(from: reportDate)
        self.description = description
        self.photos = photos
        self.conditionRatings = conditionRatings
        self.vehicles = vehicles
        self.featureUpdates = featureUpdates
        self.clientSubmissionId = clientSubmissionId
    }

    private static let isoDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        // Use the user's local time zone so that a Date picked as "today" in a
        // DatePicker (which represents local midnight) formats to the same
        // calendar day the user sees. Formatting in UTC would roll the day
        // forward for anyone west of UTC after local noon or so.
        fmt.timeZone = .current
        return fmt
    }()
}

public struct PhotoInput: Codable, Sendable {
    public let reference: String
    public let caption: String
    public init(reference: String, caption: String) {
        self.reference = reference
        self.caption = caption
    }
}

public struct ConditionRatingInput: Codable, Sendable {
    public let point: [Double]
    public let condition: String
    public init(point: [Double], condition: String) {
        self.point = point
        self.condition = condition
    }
}

public struct VehicleInput: Codable, Sendable {
    public let category: String
    public let name: String?
    public let description: String?
    public init(category: String, name: String? = nil, description: String? = nil) {
        self.category = category
        self.name = name
        self.description = description
    }
}

public struct FeatureUpdateInput: Codable, Sendable {
    public let featureId: String?
    public let finalType: String
    public let comment: String?
    public let removed: Bool
    public let created: Bool
    public let position: [Double]?
    /// Photos to attach to this feature update, up to 3. Each reference
    /// must have been returned by `POST /draft/upload`. Encoded only when
    /// non-nil so older servers that don't understand the field aren't
    /// forced to parse an empty array.
    public var photos: [PhotoInput]?
    /// Client-only key used by `SubmissionQueue` to route uploaded photo
    /// references back into this update's `photos` array after a staged
    /// (potentially offline) upload. Never sent to the server — the
    /// custom `encode(to:)` strips it before serialization. Stable across
    /// an entry's queue lifetime so retries on relaunch still line up.
    public var clientFeatureKey: String?

    public init(featureId: String?, finalType: String, comment: String? = nil, removed: Bool = false, created: Bool = false, position: [Double]? = nil, photos: [PhotoInput]? = nil, clientFeatureKey: String? = nil) {
        self.featureId = featureId
        self.finalType = finalType
        self.comment = comment
        self.removed = removed
        self.created = created
        self.position = position
        self.photos = photos
        self.clientFeatureKey = clientFeatureKey
    }

    private enum CodingKeys: String, CodingKey {
        case featureId, finalType, comment, removed, created, position, photos, clientFeatureKey
    }

    /// Encodes everything *except* `clientFeatureKey` — the server's
    /// schema doesn't know about that field, and some server validators
    /// reject unknown keys outright. Kept out of the wire payload so the
    /// field is a pure client-side routing hint.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(featureId, forKey: .featureId)
        try c.encode(finalType, forKey: .finalType)
        try c.encodeIfPresent(comment, forKey: .comment)
        try c.encode(removed, forKey: .removed)
        try c.encode(created, forKey: .created)
        try c.encodeIfPresent(position, forKey: .position)
        try c.encodeIfPresent(photos, forKey: .photos)
    }

    /// Full decode so the on-disk queue entry round-trips including the
    /// routing key — the queue stores `StoredSubmission` as JSON and
    /// needs to recover `clientFeatureKey` on relaunch.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        featureId = try c.decodeIfPresent(String.self, forKey: .featureId)
        finalType = try c.decode(String.self, forKey: .finalType)
        comment = try c.decodeIfPresent(String.self, forKey: .comment)
        removed = try c.decodeIfPresent(Bool.self, forKey: .removed) ?? false
        created = try c.decodeIfPresent(Bool.self, forKey: .created) ?? false
        position = try c.decodeIfPresent([Double].self, forKey: .position)
        photos = try c.decodeIfPresent([PhotoInput].self, forKey: .photos)
        clientFeatureKey = try c.decodeIfPresent(String.self, forKey: .clientFeatureKey)
    }
}

public struct MeResponse: Decodable {
    public let id: String
    public let email: String
    public let name: String
}

public struct Profile: Decodable, Sendable {
    public let id: String
    public let name: String
    public let location: String?
    /// Join date as a Unix epoch in milliseconds.
    public let memberSince: Int64
    public let verified: Bool
    /// Account-level badges, e.g. `SITE_ADMIN`, `SITE_MAINTAINER`. Empty for
    /// users with no elevated role. Kept as plain strings so new server-side
    /// values don't break decoding.
    public let badges: [String]
    /// Earned achievements, e.g. `TOP_CONTRIBUTOR`. Empty for users with none.
    public let achievements: [String]
    public let contributions: ProfileContributions
    public let vehicles: [ProfileVehicle]
}

public struct ProfileContributions: Decodable, Sendable {
    public let bulletinCount: Int
    public let photoCount: Int
    /// Contribution score: `6 × bulletinCount + 2 × photoCount`.
    public let totalPoints: Int
}

public struct ProfileVehicle: Decodable, Sendable {
    public let name: String
    /// `VehicleCategory` wire name ("SUV", "TRUCK", …). Kept as plain
    /// `String` for forward-compat with new server-side categories; map via
    /// `VehicleCategory(rawValue:)` when you need the typed form.
    public let category: String
    public let description: String?
    public let photoUrl: URL?
}

public enum BackroadStatusError: Error, LocalizedError {
    case notConfigured
    case notAuthenticated
    case oauthFailed(underlying: Error?)
    case apiError(status: Int, body: String?)
    case simulatedOffline

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "BackroadStatus.configure(...) was not called."
        case .notAuthenticated: return "Not signed in."
        case .oauthFailed(let err): return "OAuth flow failed: \(err?.localizedDescription ?? "unknown")"
        case .apiError(let status, let body): return "API error \(status): \(body ?? "")"
        case .simulatedOffline: return "Offline (simulated via BackroadStatus.simulateOffline)."
        }
    }
}
