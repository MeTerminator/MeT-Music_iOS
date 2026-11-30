import Foundation

struct LocalLibrarySettings: Codable, Sendable {
    static let timeoutRange = 100...30_000
    var enabled = false
    var endpoint = ""
    var preferLocalQuality = true
    var timeoutMs = 1_500

    var endpointURL: URL? {
        LocalLibraryClient.httpURL(endpoint).flatMap { $0.fragment == nil ? $0 : nil }
    }
}

struct LocalLibraryTrack: Sendable {
    let url: URL
    let quality: Quality?

    struct Quality: Decodable, Sendable {
        let level: String?
        let label: String?
        let format: String?
    }

    var displayLabel: String {
        let description = quality?.label ?? quality?.level ?? quality?.format?.uppercased()
        return description.map { "本地曲库 · \($0)" } ?? "本地曲库"
    }
}

struct SongPlaybackMetadata: Sendable {
    let cloudURL: URL?
    let requestBody: Data
}

enum LocalLibraryClient {
    private struct Response: Decodable {
        let useLocal: Bool
        let url: String?
        let quality: LocalLibraryTrack.Quality?

        enum CodingKeys: String, CodingKey {
            case useLocal = "use_local"
            case url, quality
        }
    }

    static func lookup(endpoint: URL, body: Data, timeoutMs: Int) async -> LocalLibraryTrack? {
        let timeout = Double(timeoutMs) / 1_000
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: endpoint, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return track(from: data, endpoint: endpoint)
    }

    static func track(from data: Data, endpoint: URL) -> LocalLibraryTrack? {
        guard let response = try? JSONDecoder().decode(Response.self, from: data), response.useLocal,
              let link = response.url, let url = httpURL(link, relativeTo: endpoint) else { return nil }
        let quality = response.quality
        for field in [quality?.level, quality?.label, quality?.format].compactMap({ $0 }) {
            guard !field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        }
        return LocalLibraryTrack(url: url, quality: quality)
    }

    static func httpURL(_ raw: String, relativeTo base: URL? = nil) -> URL? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let url = URL(string: value, relativeTo: base)?.absoluteURL,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              components.port.map({ (1...65_535).contains($0) }) != false else { return nil }
        return url
    }
}
