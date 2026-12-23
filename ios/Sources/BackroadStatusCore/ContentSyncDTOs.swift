import Foundation

// Wire DTOs for POST /api/integrations/v1/content/sync. Shapes match
// USER_CONTENT_SYNC.md verbatim. feature.properties is modeled as raw
// JSON (JSONValue) so arbitrary keys — including parallel arrays under
// coordinateProperties — round-trip without loss.

public struct ContentSyncRequest: Encodable, Sendable {
    public let since: Int64?
    public let mutations: [ContentMutationDTO]
    public init(since: Int64?, mutations: [ContentMutationDTO]) {
        self.since = since
        self.mutations = mutations
    }
}

public struct ContentSyncResponse: Decodable, Sendable {
    public let serverTime: Int64
    public let items: [ContentItemDTO]
    public let deletions: [ContentDeletionDTO]
    public let conflicts: [ContentConflictDTO]
    public let nextCursor: Int64?
    public let validationErrors: [ContentValidationErrorDTO]
    public let acceptedItems: [ContentItemDTO]
}

public struct ContentValidationErrorDTO: Codable, Sendable {
    public let id: String
    public let field: String
    public let code: String
    public let message: String

    public init(id: String, field: String, code: String, message: String) {
        self.id = id
        self.field = field
        self.code = code
        self.message = message
    }
}

public struct ContentMutationDTO: Codable, Sendable {
    public let op: String
    public let id: String
    public let clientUpdatedAt: Int64
    public let item: ContentItemPayloadDTO?
    public init(op: String, id: String, clientUpdatedAt: Int64, item: ContentItemPayloadDTO?) {
        self.op = op
        self.id = id
        self.clientUpdatedAt = clientUpdatedAt
        self.item = item
    }
}

public enum ContentItemVisibility: String, Codable, Sendable {
    case visible = "VISIBLE"
    case hidden = "HIDDEN"

}

public struct ContentItemPayloadDTO: Codable, Sendable {
    public let type: String
    public let name: String
    public let privacy: String
    public let visibility: ContentItemVisibility?
    public let folderId: String?
    public let parentFolderId: String?
    public let feature: JSONValue?
    public init(type: String, name: String, privacy: String, visibility: ContentItemVisibility?, folderId: String?, parentFolderId: String?, feature: JSONValue?) {
        self.type = type
        self.name = name
        self.privacy = privacy
        self.visibility = visibility
        self.folderId = folderId
        self.parentFolderId = parentFolderId
        self.feature = feature
    }
}

public struct ContentItemDTO: Decodable, Sendable {
    public let id: String
    public let userId: String?
    public let type: String
    public let name: String
    public let privacy: String
    public let visibility: ContentItemVisibility?
    public let folderId: String?
    public let parentFolderId: String?
    public let feature: JSONValue?
    public let bbox: [Double]?
    public let createdAt: Int64
    public let updatedAt: Int64
    public let deletedAt: Int64?
}

public struct ContentDeletionDTO: Decodable, Sendable {
    public let id: String
    public let deletedAt: Int64
}

public struct ContentConflictDTO: Decodable, Sendable {
    public let id: String
    public let reason: String
    public let item: ContentItemDTO?
}

// Faithfully encodes/decodes arbitrary JSON, so feature.properties can
// carry nested dicts and parallel arrays (coordinateProperties.times
// etc.) without knowing the shape ahead of time.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }
}
