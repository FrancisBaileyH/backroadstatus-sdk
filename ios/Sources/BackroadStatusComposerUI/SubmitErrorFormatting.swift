import Foundation

extension JSONEncoder {
    /// Matches the decoder DraftStore installs in `peekDraftOnDisk()` / load
    /// paths. The composer uses this to serialize a `Draft` for the
    /// queue's opaque `draftSnapshot` blob — keeping dates ISO-8601 on
    /// both sides means a resumed draft parses cleanly.
    static var iso8601: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
