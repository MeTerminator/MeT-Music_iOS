import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum APIError: LocalizedError {
    case invalidURL
    case invalidResponse(Int)
    case missingSongURL
    case invalidImageData

    var errorDescription: String? {
        switch self {
        case .invalidURL: "无法构造请求地址"
        case let .invalidResponse(status): "服务器返回状态码 \(status)"
        case .missingSongURL: "服务器未返回歌曲地址"
        case .invalidImageData: "服务器返回的封面不是有效图片"
        }
    }
}

struct APIClient: Sendable {
    static let shared = APIClient()
    private let base = URL(string: "https://music.met6.top:444/api/web")!
    private let roomBase = URL(string: "https://music.met6.top:444/api/room")!
    private let decoder: JSONDecoder = {
        let value = JSONDecoder()
        return value
    }()
    private let encoder = JSONEncoder()

    func userPlaylists(uid: String, platform: MusicPlatform = .qq) async throws -> UserPlaylistsResponse {
        try await get(base.appending(path: "user/playlist"), query: ["platform": platform.rawValue, "uid": uid, "limit": "100", "timestamp": nonce()])
    }
    func playlistDetail(id: String, platform: MusicPlatform = .qq) async throws -> PlaylistDetailResponse {
        try await get(base.appending(path: "playlist/detail"), query: ["platform": platform.rawValue, "id": id, "timestamp": nonce()])
    }
    func playlistTracks(id: String, limit: Int = 500, platform: MusicPlatform = .qq) async throws -> PlaylistTracksResponse {
        try await get(base.appending(path: "playlist/track/all"), query: ["platform": platform.rawValue, "id": id, "limit": String(limit), "timestamp": nonce()])
    }
    func songURL(id: String, quality: String, platform: MusicPlatform = .qq) async throws -> URL {
        let response: SongURLResponse = try await get(base.appending(path: "song/url/v1"), query: ["platform": platform.rawValue, "id": id, "level": quality, "timestamp": nonce()])
        guard let raw = response.data.first?.url, let url = RemoteAssetURL.make(raw) else { throw APIError.missingSongURL }
        return url
    }
    func songPlaybackMetadata(id: String, quality: String, platform: MusicPlatform,
                              preferLocalQuality: Bool) async throws -> SongPlaybackMetadata {
        let timestamp = Int64(Date.now.timeIntervalSince1970 * 1_000)
        var query = [
            "platform": platform.rawValue,
            "id": id,
            "level": quality,
            "audio_api": "2",
            "timestamp": String(timestamp),
        ]
        if platform == .qq { query["codecs"] = "mp3,aac,flac" }
        let data = try await getData(base.appending(path: "song/url/v1"), query: query)
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = response["code"] as? Int, code == 200,
              let tracks = response["data"] as? [[String: Any]] else {
            throw APIError.missingSongURL
        }
        var body: [String: Any] = query
        if platform == .netease, let numericID = Int64(id) { body["id"] = numericID }
        body["audio_api"] = 2
        body["timestamp"] = timestamp
        body["data"] = tracks
        body["code"] = code
        body["prefer_local_quality"] = preferLocalQuality
        return .init(
            cloudURL: RemoteAssetURL.make(tracks.first?["url"] as? String),
            requestBody: try JSONSerialization.data(withJSONObject: body)
        )
    }

    func lyric(id: String, platform: MusicPlatform = .qq) async throws -> LyricResponse {
        try await get(base.appending(path: "lyric/new"), query: ["platform": platform.rawValue, "id": id])
    }
    func ttml(mid: String, platform: MusicPlatform = .qq) async throws -> TTMLLyricResponse {
        try await get(base.appending(path: "lyric/ttml"), query: ["platform": platform.rawValue, "mid": mid])
    }
    func checkRoom(code: String) async throws -> CheckRoomResponse {
        try await get(roomBase.appending(path: "check"), query: ["code": code])
    }
    func createRoom() async throws -> CreateRoomResponse {
        try await post(roomBase.appending(path: "create"), body: Optional<String>.none)
    }
    func renewRoom(code: String) async throws -> RenewRoomResponse {
        try await post(roomBase.appending(path: "renew"), body: ["code": code])
    }
    func serverTime() async throws -> ServerTimeResponse {
        try await get(roomBase.appending(path: "time"), query: [:])
    }

    private func nonce() -> String { String(Int.random(in: 0...99_999_999)) }

    private func get<Response: Decodable>(_ url: URL, query: [String: String]) async throws -> Response {
        let data = try await getData(url, query: query)
        return try decoder.decode(Response.self, from: data)
    }

    private func getData(_ url: URL, query: [String: String]) async throws -> Data {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw APIError.invalidURL }
        components.queryItems = query.map(URLQueryItem.init)
        guard let finalURL = components.url else { throw APIError.invalidURL }
        let (data, response) = try await URLSession.shared.data(from: finalURL)
        try validate(response)
        return data
    }

    private func post<Response: Decodable, Body: Encodable>(_ url: URL, body: Body?) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let body {
            request.httpBody = try encoder.encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response)
        return try decoder.decode(Response.self, from: data)
    }

    private func validate(_ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw APIError.invalidResponse(status) }
    }
}
