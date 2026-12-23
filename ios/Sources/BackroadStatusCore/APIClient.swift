import Foundation
import OSLog

/// Hands back a fresh bearer token. The `forceRefresh` flag is set when the
/// server rejects the previous token with 401 — ``APIClient`` retries each
/// request exactly once with `forceRefresh: true` so stale/revoked access
/// tokens get rotated transparently instead of surfacing as auth errors.
typealias TokenProvider = @Sendable (_ forceRefresh: Bool) async throws -> String

final class APIClient {

    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    init(session: URLSession = .shared) {
        self.session = session
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
    }

    /// Streams canonical geometry for every road inside `bounds` from the
    /// server's NDJSON endpoint, invoking `onRoad` as each line is parsed.
    /// One line per road, same shape as `/paths/{id}`. A dropped connection
    /// mid-stream aborts with the partial state already in the caller's
    /// callback — there is no server-side resume cursor.
    func streamPathsGeometry(
        issuer: URL,
        tokenProvider: TokenProvider,
        bounds: GeographicBounds,
        onRoad: @Sendable (RoadDetail) async -> Void
    ) async throws {
        let bbox = "\(bounds.westLongitude),\(bounds.southLatitude),\(bounds.eastLongitude),\(bounds.northLatitude)"
        var components = URLComponents(url: integrationsV1(issuer: issuer).appendingPathComponent("paths/geometry.ndjson"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "bbox", value: bbox)]
        let url = components.url!

        let (bytes, http) = try await streamWithAuthRetry(tokenProvider: tokenProvider) { token in
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
            return req
        }

        guard (200..<300).contains(http.statusCode) else {
            // Drain the (likely small) error body for the message.
            var body = Data()
            for try await byte in bytes { body.append(byte) }
            let text = String(data: body, encoding: .utf8) ?? "<non-UTF8 body>"
            throw BackroadStatusError.apiError(status: http.statusCode, body: text)
        }

        for try await line in bytes.lines {
            if line.isEmpty { continue }
            guard let lineData = line.data(using: .utf8) else { continue }
            let dto: IntegrationPathDTO
            do {
                dto = try decoder.decode(IntegrationPathDTO.self, from: lineData)
            } catch {
                BackroadStatusLog.api.error("NDJSON line decode failed: \(error.localizedDescription, privacy: .public); preview: \(line.prefix(200), privacy: .public)")
                continue
            }
            await onRoad(dto.toRoadDetail())
        }
    }

    func syncContent(tokenProvider: TokenProvider, issuer: URL, body: ContentSyncRequest) async throws -> ContentSyncResponse {
        let url = integrationsV1(issuer: issuer).appendingPathComponent("content").appendingPathComponent("sync")
        return try await post(url: url, tokenProvider: tokenProvider, body: body)
    }

    func fetchContentGeometry(tokenProvider: TokenProvider, issuer: URL, id: String) async throws -> ContentItemDTO {
        let url = integrationsV1(issuer: issuer).appendingPathComponent("content").appendingPathComponent(id).appendingPathComponent("geometry")
        return try await get(url: url, tokenProvider: tokenProvider)
    }

    func me(tokenProvider: TokenProvider, issuer: URL) async throws -> MeResponse {
        let url = integrationsV1(issuer: issuer).appendingPathComponent("me")
        return try await get(url: url, tokenProvider: tokenProvider)
    }

    func profile(tokenProvider: TokenProvider, issuer: URL, id: String) async throws -> Profile {
        let url = integrationsV1(issuer: issuer).appendingPathComponent("profile").appendingPathComponent(id)
        return try await get(url: url, tokenProvider: tokenProvider)
    }

    func createBulletin(tokenProvider: TokenProvider, issuer: URL, input: CreateBulletinInput) async throws -> Bulletin {
        let url = integrationsV1(issuer: issuer).appendingPathComponent("bulletins")
        BackroadStatusLog.api.notice("createBulletin POST \(url.absoluteString, privacy: .public) clientSubmissionId=\(input.clientSubmissionId, privacy: .public) pathId=\(input.pathId, privacy: .public)")
        return try await post(url: url, tokenProvider: tokenProvider, body: input)
    }

    /// PUT /bulletins/{id}. Caller must own the bulletin and be within the
    /// server's 7-day edit window; the server returns 400/403 otherwise.
    /// The `pathId` on `input` is set by the composer but ignored by the
    /// update endpoint (per the public API docs — pathId is create-only).
    func updateBulletin(tokenProvider: TokenProvider, issuer: URL, id: String, input: CreateBulletinInput) async throws -> Bulletin {
        let url = integrationsV1(issuer: issuer).appendingPathComponent("bulletins").appendingPathComponent(id)
        BackroadStatusLog.api.notice("updateBulletin PUT \(url.absoluteString, privacy: .public) bulletinId=\(id, privacy: .public)")
        return try await put(url: url, tokenProvider: tokenProvider, body: input)
    }

    /// DELETE /bulletins/{id}. Server returns 204 on success; caller must
    /// own the bulletin and be within the 48-hour delete window.
    func deleteBulletin(tokenProvider: TokenProvider, issuer: URL, id: String) async throws {
        let url = integrationsV1(issuer: issuer).appendingPathComponent("bulletins").appendingPathComponent(id)
        BackroadStatusLog.api.notice("deleteBulletin DELETE \(url.absoluteString, privacy: .public) bulletinId=\(id, privacy: .public)")
        try await sendNoBody(tokenProvider: tokenProvider) { token in
            var req = URLRequest(url: url)
            req.httpMethod = "DELETE"
            self.applyCommonHeaders(&req, token: token)
            return req
        }
    }

    func road(tokenProvider: TokenProvider, issuer: URL, id: String) async throws -> RoadDetail {
        let url = integrationsV1(issuer: issuer).appendingPathComponent("paths").appendingPathComponent(id)
        let dto: IntegrationPathDTO = try await get(url: url, tokenProvider: tokenProvider)
        return dto.toRoadDetail()
    }

    func bulletinsForPath(
        tokenProvider: TokenProvider,
        issuer: URL,
        pathId: String,
        page: Int,
        pageSize: Int
    ) async throws -> BulletinPage {
        var components = URLComponents(
            url: integrationsV1(issuer: issuer)
                .appendingPathComponent("paths")
                .appendingPathComponent(pathId)
                .appendingPathComponent("bulletins"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "pageSize", value: String(pageSize)),
        ]
        return try await get(url: components.url!, tokenProvider: tokenProvider)
    }

    func bulletinsFeed(
        tokenProvider: TokenProvider,
        issuer: URL,
        page: Int,
        pageSize: Int
    ) async throws -> BulletinPage {
        var components = URLComponents(
            url: integrationsV1(issuer: issuer)
                .appendingPathComponent("bulletins")
                .appendingPathComponent("feed"),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "pageSize", value: String(pageSize)),
        ]
        return try await get(url: components.url!, tokenProvider: tokenProvider)
    }

    func uploadDraftPhoto(tokenProvider: TokenProvider, issuer: URL, data: Data, fileName: String) async throws -> DraftPhoto {
        let url = integrationsV1(issuer: issuer).appendingPathComponent("draft").appendingPathComponent("upload")
        let boundary = "BackroadStatus-\(UUID().uuidString)"
        let body = Self.multipartBody(boundary: boundary, fieldName: "file", fileName: fileName, mimeType: "image/jpeg", data: data)

        let (respData, http) = try await fetchWithAuthRetry(tokenProvider: tokenProvider) { token in
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            return req
        }

        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: respData, encoding: .utf8) ?? "<non-UTF8 body>"
            BackroadStatusLog.api.error("\(http.statusCode, privacy: .public) \(url.absoluteString, privacy: .public) — body: \(body.prefix(500), privacy: .public)")
            throw BackroadStatusError.apiError(status: http.statusCode, body: body)
        }
        return try decoder.decode(DraftPhoto.self, from: respData)
    }

    private static func multipartBody(boundary: String, fieldName: String, fileName: String, mimeType: String, data: Data) -> Data {
        var body = Data()
        let newline = "\r\n"
        body.append("--\(boundary)\(newline)".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(fileName)\"\(newline)".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\(newline)\(newline)".data(using: .utf8)!)
        body.append(data)
        body.append("\(newline)--\(boundary)--\(newline)".data(using: .utf8)!)
        return body
    }

    private func integrationsV1(issuer: URL) -> URL {
        issuer
            .appendingPathComponent("api")
            .appendingPathComponent("integrations")
            .appendingPathComponent("v1")
    }

    private func get<T: Decodable>(url: URL, tokenProvider: TokenProvider) async throws -> T {
        try await send(tokenProvider: tokenProvider) { token in
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            self.applyCommonHeaders(&req, token: token)
            return req
        }
    }

    private func post<Body: Encodable, Response: Decodable>(url: URL, tokenProvider: TokenProvider, body: Body) async throws -> Response {
        let data = try encoder.encode(body)
        return try await send(tokenProvider: tokenProvider) { token in
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            self.applyCommonHeaders(&req, token: token)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = data
            return req
        }
    }

    private func put<Body: Encodable, Response: Decodable>(url: URL, tokenProvider: TokenProvider, body: Body) async throws -> Response {
        let data = try encoder.encode(body)
        return try await send(tokenProvider: tokenProvider) { token in
            var req = URLRequest(url: url)
            req.httpMethod = "PUT"
            self.applyCommonHeaders(&req, token: token)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = data
            return req
        }
    }

    /// Runs a request that does not expect a JSON body back (e.g. DELETE
    /// → 204). Reuses the same 401-refresh retry path as `send(...)`.
    private func sendNoBody(
        tokenProvider: TokenProvider,
        makeRequest: @escaping (String) -> URLRequest
    ) async throws {
        let (data, http) = try await fetchWithAuthRetry(tokenProvider: tokenProvider, makeRequest: makeRequest)
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "<non-UTF8 body>"
            BackroadStatusLog.api.error("\(http.statusCode, privacy: .public) \(http.url?.absoluteString ?? "?", privacy: .public) — body: \(body.prefix(1000), privacy: .public)")
            throw BackroadStatusError.apiError(status: http.statusCode, body: body)
        }
        BackroadStatusLog.api.notice("\(http.statusCode, privacy: .public) \(http.url?.absoluteString ?? "?", privacy: .public)")
    }

    private func applyCommonHeaders(_ req: inout URLRequest, token: String) {
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
    }

    // MARK: Public /api/integrations/v1/paths wire DTOs

    struct IntegrationPathDTO: Decodable {
        let id: String
        let name: String
        let aliases: [String]?
        let location: String?
        let region: String?
        let description: String?
        let lengthMeters: Double?
        let lastConditionUpdate: Int64?
        let owner: String?
        let notices: [NoticeDTO]?
        let geometry: GeometryDTO
        let features: [FeatureDTO]?

        struct GeometryDTO: Decodable {
            let type: String
            let segments: [SegmentDTO]
        }

        struct SegmentDTO: Decodable {
            let condition: String
            let startMeters: Double
            let endMeters: Double
            let lastUpdatedAt: Int64
            /// Ordered `[lon, lat]` coords for this segment.
            let coordinates: [[Double]]
        }

        struct NoticeDTO: Decodable {
            let title: String
            let message: String
            let type: String
            let category: String
        }

        struct FeatureDTO: Decodable {
            let id: String?
            let type: String
            let displayName: String
            let description: String?
            let lastUpdatedAt: Int64?
            /// `[lon, lat]`.
            let position: [Double]
        }

        func toRoadDetail() -> RoadDetail {
            let segments = geometry.segments
            let coordinates = Self.flatten(segments: segments)
            let conditionPoints: [RoadConditionPoint] = segments.compactMap { seg in
                guard let last = seg.coordinates.last, last.count >= 2 else { return nil }
                return RoadConditionPoint(point: last, condition: seg.condition)
            }
            let conditionSegments = segments.map {
                RoadConditionSegment(
                    condition: $0.condition,
                    startMeters: $0.startMeters,
                    endMeters: $0.endMeters,
                    lastUpdatedAtMillis: $0.lastUpdatedAt
                )
            }
            let roadFeatures: [RoadFeatureDetail] = (features ?? []).compactMap { f in
                guard let fid = f.id else { return nil }
                return RoadFeatureDetail(
                    id: fid,
                    type: f.type,
                    displayName: f.displayName,
                    description: (f.description?.isEmpty == true) ? nil : f.description,
                    position: f.position
                )
            }
            let roadNotices = (notices ?? []).map {
                RoadNotice(title: $0.title, message: $0.message, type: $0.type, category: $0.category)
            }
            return RoadDetail(
                id: id,
                name: name,
                coordinates: coordinates,
                features: roadFeatures,
                conditions: conditionPoints,
                aliases: aliases ?? [],
                location: location,
                region: region,
                owner: owner,
                roadDescription: description,
                lengthMeters: lengthMeters ?? 0,
                lastConditionUpdateMillis: lastConditionUpdate ?? 0,
                notices: roadNotices,
                conditionSegments: conditionSegments
            )
        }

        /// Concatenates per-segment coord arrays, skipping shared seam points
        /// where one segment's last coord equals the next segment's first.
        private static func flatten(segments: [SegmentDTO]) -> [[Double]] {
            var flat: [[Double]] = []
            for segment in segments {
                for coord in segment.coordinates where flat.last != coord {
                    flat.append(coord)
                }
            }
            return flat
        }
    }

    private func send<T: Decodable>(
        tokenProvider: TokenProvider,
        makeRequest: @escaping (String) -> URLRequest
    ) async throws -> T {
        let (data, http) = try await fetchWithAuthRetry(tokenProvider: tokenProvider, makeRequest: makeRequest)
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "<non-UTF8 body>"
            BackroadStatusLog.api.error("\(http.statusCode, privacy: .public) \(http.url?.absoluteString ?? "?", privacy: .public) — body: \(body.prefix(1000), privacy: .public)")
            throw BackroadStatusError.apiError(status: http.statusCode, body: body)
        }
        BackroadStatusLog.api.notice("\(http.statusCode, privacy: .public) \(http.url?.absoluteString ?? "?", privacy: .public) — \(data.count, privacy: .public) bytes")
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            // Surface the first ~500 bytes of what the server actually returned
            // so decode mismatches are self-diagnosable.
            let preview = String(data: data.prefix(500), encoding: .utf8) ?? "<non-UTF8 body>"
            BackroadStatusLog.api.error("Decode failed for \(http.url?.absoluteString ?? "?", privacy: .public): \(error.localizedDescription, privacy: .public)")
            BackroadStatusLog.api.error("Body preview: \(preview, privacy: .public)")
            throw BackroadStatusError.apiError(
                status: http.statusCode,
                body: "Decode failed: \(error). Body preview: \(preview)"
            )
        }
    }

    /// Streaming counterpart to `fetchWithAuthRetry`: returns the open
    /// byte stream + response without reading the body, so the caller can
    /// consume it incrementally. Same 401-retry policy — but the retry
    /// can only fire on the response headers; a 401 arriving in the
    /// middle of a stream isn't physically possible.
    private func streamWithAuthRetry(
        tokenProvider: TokenProvider,
        makeRequest: (String) -> URLRequest
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        if BackroadStatus.simulateOffline {
            throw BackroadStatusError.simulatedOffline
        }
        let firstToken = try await tokenProvider(false)
        let firstReq = makeRequest(firstToken)
        let (firstBytes, firstResp) = try await session.bytes(for: firstReq)
        guard let firstHttp = firstResp as? HTTPURLResponse else {
            throw BackroadStatusError.apiError(status: -1, body: nil)
        }
        guard firstHttp.statusCode == 401 else {
            return (firstBytes, firstHttp)
        }

        BackroadStatusLog.api.notice("401 \(firstReq.url?.absoluteString ?? "?", privacy: .public) — forcing token refresh and retrying once")
        let refreshedToken = try await tokenProvider(true)
        let retryReq = makeRequest(refreshedToken)
        let (retryBytes, retryResp) = try await session.bytes(for: retryReq)
        guard let retryHttp = retryResp as? HTTPURLResponse else {
            throw BackroadStatusError.apiError(status: -1, body: nil)
        }
        return (retryBytes, retryHttp)
    }

    /// Builds a request with the current access token and runs it; if the
    /// server returns 401, forces a token refresh and retries exactly once.
    ///
    /// The retry covers two failure modes we can't tell apart from the
    /// client: (1) AppAuth handing back a stale access token because
    /// `performAction` short-circuited its freshness check, and (2) the
    /// server revoking the token mid-session before its expiry. In both
    /// cases a forced refresh is the correct response.
    ///
    /// Retries are attempted only once — if the refreshed token also gets a
    /// 401, we return that response and let the caller surface it (which
    /// typically means the refresh token itself is dead; AppAuth's
    /// `authState(_:didEncounterAuthorizationError:)` will have fired and
    /// cleared local state).
    private func fetchWithAuthRetry(
        tokenProvider: TokenProvider,
        makeRequest: (String) -> URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        if BackroadStatus.simulateOffline {
            throw BackroadStatusError.simulatedOffline
        }
        let firstToken = try await tokenProvider(false)
        let firstReq = makeRequest(firstToken)
        let (data, response) = try await session.data(for: firstReq)
        guard let http = response as? HTTPURLResponse else {
            throw BackroadStatusError.apiError(status: -1, body: nil)
        }
        guard http.statusCode == 401 else {
            return (data, http)
        }

        BackroadStatusLog.api.notice("401 \(firstReq.url?.absoluteString ?? "?", privacy: .public) — forcing token refresh and retrying once")
        let refreshedToken = try await tokenProvider(true)
        let retryReq = makeRequest(refreshedToken)
        let (retryData, retryResponse) = try await session.data(for: retryReq)
        guard let retryHttp = retryResponse as? HTTPURLResponse else {
            throw BackroadStatusError.apiError(status: -1, body: nil)
        }
        return (retryData, retryHttp)
    }
}
