import Foundation
import OSLog
import BackroadStatusCore

/// Per-photo metadata persisted with a draft. The bytes live in a sidecar
/// file at `DraftPhotos/<id>.jpg` so the draft JSON stays small and cheap
/// to rewrite on every keystroke. `reference` is populated when the photo
/// has made it up to the server; nil means it still needs uploading.
struct DraftPhotoMeta: Codable, Equatable, Identifiable {
    let id: UUID
    var caption: String
    var reference: String?
}

/// Snapshot of composer state persisted so the user can close the app in
/// the middle of writing a report (offline-while-driving, interruption,
/// plain forgetfulness) and pick up right where they left off.
struct Draft: Codable {
    /// SDK-internal draft id. Separate from `clientSubmissionId` which is
    /// what the server dedupes on; keeping them distinct lets us iterate
    /// the draft without rotating the idempotency key.
    let id: UUID
    /// Stable across the draft's lifetime so retries after Submit always
    /// dedupe on the server, even across app relaunches.
    let clientSubmissionId: String
    let roadId: String
    var roadName: String?
    var createdAt: Date
    var updatedAt: Date

    var reportDate: Date
    var description: String

    var startStep: CGFloat
    var conditions: [ConditionEntry]

    var verifyMode: Bool
    var verifyValues: [CGFloat]

    var featureStatuses: [String: FeatureStatus]
    var featureChangeTypes: [String: String]
    var featureChangeComments: [String: String]
    var featureRemoved: [String: Bool]
    var createdFeatures: [CreatedFeature]

    /// Vehicle categories the user ticked under "Modes of Travel". Optional
    /// on the API side; composer caps selection at 3.
    var vehicles: [VehicleCategory]

    /// Photos attached to the draft. Bytes live at
    /// `DraftPhotos/<id>.jpg`; the meta here carries id + caption + the
    /// upload reference once the server has it.
    var photos: [DraftPhotoMeta]

    /// Photos attached to individual features. Keys are discovered
    /// feature ids or created features' `id.uuidString`. Bytes live in
    /// the same `DraftPhotos/<id>.jpg` sidecar as road-level photos.
    var featurePhotos: [String: [DraftPhotoMeta]]

    /// Snapshot of the road detail at the time the draft was last saved.
    /// Lets the composer render the map and populate the condition slider
    /// without hitting `/paths/{id}` — critical for offline resume where
    /// the user zoomed over, tapped a road, and saved a draft before
    /// losing signal. A live fetch still runs in the background once
    /// online and upgrades this cache if the geometry gets richer.
    var cachedRoad: RoadDetail?

    /// Tolerates old drafts written before `photos` existed — missing
    /// field decodes as [] instead of blowing up and discarding the draft.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.clientSubmissionId = try c.decode(String.self, forKey: .clientSubmissionId)
        self.roadId = try c.decode(String.self, forKey: .roadId)
        self.roadName = try c.decodeIfPresent(String.self, forKey: .roadName)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        self.reportDate = try c.decode(Date.self, forKey: .reportDate)
        self.description = try c.decode(String.self, forKey: .description)
        self.startStep = try c.decode(CGFloat.self, forKey: .startStep)
        self.conditions = try c.decode([ConditionEntry].self, forKey: .conditions)
        self.verifyMode = try c.decode(Bool.self, forKey: .verifyMode)
        self.verifyValues = try c.decode([CGFloat].self, forKey: .verifyValues)
        self.featureStatuses = try c.decode([String: FeatureStatus].self, forKey: .featureStatuses)
        self.featureChangeTypes = try c.decode([String: String].self, forKey: .featureChangeTypes)
        self.featureChangeComments = try c.decode([String: String].self, forKey: .featureChangeComments)
        self.featureRemoved = try c.decode([String: Bool].self, forKey: .featureRemoved)
        self.createdFeatures = try c.decode([CreatedFeature].self, forKey: .createdFeatures)
        self.vehicles = try c.decodeIfPresent([VehicleCategory].self, forKey: .vehicles) ?? []
        self.photos = try c.decodeIfPresent([DraftPhotoMeta].self, forKey: .photos) ?? []
        self.featurePhotos = try c.decodeIfPresent([String: [DraftPhotoMeta]].self, forKey: .featurePhotos) ?? [:]
        self.cachedRoad = try c.decodeIfPresent(RoadDetail.self, forKey: .cachedRoad)
    }

    init(
        id: UUID,
        clientSubmissionId: String,
        roadId: String,
        roadName: String?,
        createdAt: Date,
        updatedAt: Date,
        reportDate: Date,
        description: String,
        startStep: CGFloat,
        conditions: [ConditionEntry],
        verifyMode: Bool,
        verifyValues: [CGFloat],
        featureStatuses: [String: FeatureStatus],
        featureChangeTypes: [String: String],
        featureChangeComments: [String: String],
        featureRemoved: [String: Bool],
        createdFeatures: [CreatedFeature],
        vehicles: [VehicleCategory],
        photos: [DraftPhotoMeta],
        featurePhotos: [String: [DraftPhotoMeta]] = [:],
        cachedRoad: RoadDetail?
    ) {
        self.id = id
        self.clientSubmissionId = clientSubmissionId
        self.roadId = roadId
        self.roadName = roadName
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.reportDate = reportDate
        self.description = description
        self.startStep = startStep
        self.conditions = conditions
        self.verifyMode = verifyMode
        self.verifyValues = verifyValues
        self.featureStatuses = featureStatuses
        self.featureChangeTypes = featureChangeTypes
        self.featureChangeComments = featureChangeComments
        self.featureRemoved = featureRemoved
        self.createdFeatures = createdFeatures
        self.vehicles = vehicles
        self.photos = photos
        self.featurePhotos = featurePhotos
        self.cachedRoad = cachedRoad
    }
}

/// Multi-draft store backed by one JSON file per draft under
/// `BackroadStatus/Drafts/<draftId>.json` in Application Support.
///
/// One draft per road is the rule: the composer looks up by `roadId` when
/// opening, so two reports for the same road share a single draft slot and
/// auto-resume. Different roads can each have their own in-flight draft,
/// which is what lets the Pending Bulletins view list them.
///
/// `@Published drafts` exposes the full list for SwiftUI observers; look
/// up a specific one with `draft(forRoadId:)`.
@MainActor
public final class DraftStore: ObservableObject {
    public static let shared = DraftStore()

    @Published private(set) var drafts: [Draft] = []

    /// Public count for host apps that want to badge the Pending Bulletins
    /// entry point. Observing the store via `@ObservedObject` will refresh
    /// this whenever drafts are added, saved, or discarded.
    public var count: Int { drafts.count }

    private let draftsDirectory: URL

    init(draftsDirectory: URL = DraftStore.defaultDraftsDirectory()) {
        self.draftsDirectory = draftsDirectory
        try? FileManager.default.createDirectory(
            at: draftsDirectory,
            withIntermediateDirectories: true
        )
        Self.migrateLegacyDraftIfNeeded(into: draftsDirectory)
        self.drafts = Self.loadAllFromDisk(url: draftsDirectory)
    }

    func draft(forRoadId roadId: String) -> Draft? {
        drafts.first { $0.roadId == roadId }
    }

    func draft(id: UUID) -> Draft? {
        drafts.first { $0.id == id }
    }

    func save(_ draft: Draft) {
        var updated = draft
        updated.updatedAt = Date()
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted]
            let data = try encoder.encode(updated)
            try data.write(to: fileURL(for: updated.id), options: [.atomic])
            if let i = drafts.firstIndex(where: { $0.id == updated.id }) {
                drafts[i] = updated
            } else {
                drafts.append(updated)
            }
        } catch {
            BackroadStatusLog.composer.error("Failed to persist draft: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Discards a single draft and its referenced photo bytes.
    func discard(id: UUID) {
        let discarded = drafts.first(where: { $0.id == id })
        let gonePhotos = (discarded?.photos.map(\.id) ?? [])
            + (discarded?.featurePhotos.values.flatMap { $0.map(\.id) } ?? [])
        try? FileManager.default.removeItem(at: fileURL(for: id))
        drafts.removeAll { $0.id == id }
        // Only remove photo bytes if no surviving draft still references
        // them (shouldn't happen under current rules — photo ids are draft-
        // local — but belt and suspenders in case a future caller shares).
        let stillReferenced = Set(drafts.flatMap { draft in
            draft.photos.map(\.id) + draft.featurePhotos.values.flatMap { $0.map(\.id) }
        })
        for pid in gonePhotos where !stillReferenced.contains(pid) {
            removePhoto(id: pid)
        }
    }

    /// Discards every draft on disk. Used by submit cleanup when it needs to
    /// wipe the slate (tests, legacy fallback) — prefer `discard(id:)`.
    func discardAll() {
        for draft in drafts {
            try? FileManager.default.removeItem(at: fileURL(for: draft.id))
        }
        try? FileManager.default.removeItem(at: Self.photosDirectory())
        drafts = []
    }

    private func fileURL(for id: UUID) -> URL {
        draftsDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    // MARK: Photo bytes

    /// Writes the raw photo bytes for a draft photo id. The composer calls
    /// this once per picked image; the draft JSON's `DraftPhotoMeta` entry
    /// references the id so load-on-resume can pair them back up.
    func writePhoto(id: UUID, data: Data) {
        let dir = Self.photosDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(id.uuidString).jpg")
        do {
            try data.write(to: url, options: [.atomic])
        } catch {
            BackroadStatusLog.composer.error("Failed to persist draft photo \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func readPhoto(id: UUID) -> Data? {
        let url = Self.photosDirectory().appendingPathComponent("\(id.uuidString).jpg")
        return try? Data(contentsOf: url)
    }

    func removePhoto(id: UUID) {
        let url = Self.photosDirectory().appendingPathComponent("\(id.uuidString).jpg")
        try? FileManager.default.removeItem(at: url)
    }

    /// Prunes photo files not referenced by any current draft. Call after a
    /// save/discard so removed photos don't linger on disk. The union is
    /// taken across every draft: a photo id is kept if *any* draft uses it.
    func pruneOrphanPhotos(extraKeep: Set<UUID> = []) {
        let dir = Self.photosDirectory()
        let referenced = Set(drafts.flatMap { draft in
            draft.photos.map(\.id) + draft.featurePhotos.values.flatMap { $0.map(\.id) }
        }).union(extraKeep)
        guard let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in contents {
            let stem = url.deletingPathExtension().lastPathComponent
            if let uuid = UUID(uuidString: stem), !referenced.contains(uuid) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: Storage

    nonisolated static func defaultDraftsDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("BackroadStatus", isDirectory: true)
            .appendingPathComponent("Drafts", isDirectory: true)
    }

    nonisolated static func photosDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("BackroadStatus", isDirectory: true)
            .appendingPathComponent("DraftPhotos", isDirectory: true)
    }

    /// Legacy single-draft path (`BackroadStatus/draft.json`). If it still
    /// exists on first launch after upgrade, slide it into the drafts
    /// directory keyed by its own id so the user doesn't lose work.
    private static func legacyDraftURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("BackroadStatus", isDirectory: true)
            .appendingPathComponent("draft.json")
    }

    private static func migrateLegacyDraftIfNeeded(into directory: URL) {
        let legacy = legacyDraftURL()
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        defer { try? FileManager.default.removeItem(at: legacy) }
        guard let data = try? Data(contentsOf: legacy) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let draft = try? decoder.decode(Draft.self, from: data) else { return }
        let dest = directory.appendingPathComponent("\(draft.id.uuidString).json")
        // If a drafts/<id>.json already exists we leave it in place — the
        // live file is newer than whatever the legacy slot held.
        guard !FileManager.default.fileExists(atPath: dest.path) else { return }
        try? data.write(to: dest, options: [.atomic])
    }

    nonisolated private static func loadAllFromDisk(url: URL) -> [Draft] {
        guard let contents = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return contents
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(Draft.self, from: Data(contentsOf: $0)) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Non-isolated synchronous peek at the drafts on disk. Lets the
    /// composer decide on its initial render whether a same-road draft
    /// exists without needing to hop onto the main actor first.
    nonisolated static func peekDrafts() -> [Draft] {
        loadAllFromDisk(url: defaultDraftsDirectory())
    }
}
