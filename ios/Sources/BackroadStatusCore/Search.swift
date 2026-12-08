import Foundation

/// One match from the BackroadStatus path index. Pass `id` back to
/// ``BackroadStatus/searchPath(id:)`` to resolve the full geometry.
///
/// Host apps that want to merge these with third-party geocoder results
/// (e.g. ArcGIS, Mapbox) should do so above the SDK — the SDK deliberately
/// stays scoped to BackroadStatus's own backend.
public struct PathSearchSuggestion: Sendable, Identifiable, Equatable, Hashable, Codable {
    public let id: String
    public let name: String
    public let region: String

    public init(id: String, name: String, region: String) {
        self.id = id
        self.name = name
        self.region = region
    }
}

extension APIClient {

    func searchPathSuggestions(issuer: URL, query: String, limit: Int) async throws -> [PathSearchSuggestion] {
        if BackroadStatus.simulateOffline {
            throw BackroadStatusError.simulatedOffline
        }
        var components = URLComponents(url: issuer.appendingPathComponent("api/paths/search/suggestions"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        var req = URLRequest(url: components.url!)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw BackroadStatusError.apiError(status: status, body: String(data: data, encoding: .utf8))
        }
        let dto = try JSONDecoder().decode(SuggestionsDTO.self, from: data)
        return dto.matches.map { PathSearchSuggestion(id: $0.id, name: $0.name, region: $0.region) }
    }

    func searchPath(issuer: URL, id: String) async throws -> RoadDetail {
        if BackroadStatus.simulateOffline {
            throw BackroadStatusError.simulatedOffline
        }
        var components = URLComponents(url: issuer.appendingPathComponent("api/paths/search"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "id", value: id)]
        var req = URLRequest(url: components.url!)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw BackroadStatusError.apiError(status: status, body: String(data: data, encoding: .utf8))
        }
        let dto = try JSONDecoder().decode(RoadFeatureCollectionDTO.self, from: data)
        guard let road = Self.decodeRoad(from: dto.features, fallbackId: id) else {
            throw BackroadStatusError.apiError(status: 200, body: "Path search response did not contain road geometry")
        }
        return road
    }

    private struct SuggestionsDTO: Decodable {
        let matches: [Match]
        struct Match: Decodable {
            let id: String
            let name: String
            let region: String
        }
    }
}
