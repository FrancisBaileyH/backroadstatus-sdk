import Foundation

/// One match from the search suggestions endpoint. Pass `id` back to
/// ``BackroadStatus/geocodePlace(id:)`` to resolve coordinates. Results may
/// be either places (addresses, POIs) or roads.
///
/// Host apps that want to merge these with third-party geocoder results
/// (e.g. ArcGIS, Mapbox) should do so above the SDK — the SDK deliberately
/// stays scoped to BackroadStatus's own backend.
public struct SearchSuggestion: Sendable, Identifiable, Equatable, Hashable, Codable {
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }

    private enum CodingKeys: String, CodingKey {
        case id = "placeId"
        case text
    }
}

/// Resolved location from the geocode endpoint. `coordinates` is `[lon, lat]`.
/// Inspect ``placeTypes`` (or ``isRoad``) to distinguish a road from a
/// place/POI — both share this shape.
public struct GeocodeResult: Sendable, Equatable, Codable {
    public let id: String
    /// Human-readable label, e.g. `"Main Entrance, 3935 Kincaid St, Burnaby, BC"`.
    public let name: String
    /// `[lon, lat]`.
    public let coordinates: [Double]
    /// Raw `place_type` array from the server, e.g. `["road"]`. Kept as plain
    /// strings so new server-side values don't break decoding.
    public let placeTypes: [String]

    public var isRoad: Bool { placeTypes.contains("road") }

    public init(id: String, name: String, coordinates: [Double], placeTypes: [String]) {
        self.id = id
        self.name = name
        self.coordinates = coordinates
        self.placeTypes = placeTypes
    }
}

extension APIClient {

    func searchPlaces(issuer: URL, query: String, limit: Int) async throws -> [SearchSuggestion] {
        if BackroadStatus.simulateOffline {
            throw BackroadStatusError.simulatedOffline
        }
        var components = URLComponents(url: issuer.appendingPathComponent("api/place/search/suggestions"), resolvingAgainstBaseURL: false)!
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
        return try JSONDecoder().decode(SuggestionsDTO.self, from: data).suggestions
    }

    func geocodePlace(issuer: URL, id: String) async throws -> GeocodeResult {
        if BackroadStatus.simulateOffline {
            throw BackroadStatusError.simulatedOffline
        }
        var components = URLComponents(url: issuer.appendingPathComponent("api/place/geocode"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "id", value: id)]
        var req = URLRequest(url: components.url!)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw BackroadStatusError.apiError(status: status, body: String(data: data, encoding: .utf8))
        }
        let feature = try JSONDecoder().decode(GeocodeDTO.self, from: data).place
        return GeocodeResult(
            id: feature.id,
            name: feature.placeName ?? feature.text,
            coordinates: feature.geometry.coordinates,
            placeTypes: feature.placeType
        )
    }

    private struct SuggestionsDTO: Decodable {
        let suggestions: [SearchSuggestion]
    }

    private struct GeocodeDTO: Decodable {
        let place: Feature
        struct Feature: Decodable {
            let id: String
            let text: String
            let placeName: String?
            let placeType: [String]
            let geometry: Geometry
            struct Geometry: Decodable {
                let coordinates: [Double]
            }
            private enum CodingKeys: String, CodingKey {
                case id, text, geometry
                case placeName = "place_name"
                case placeType = "place_type"
            }
        }
    }
}
