import Foundation
import Testing
@testable import MeTMusic

@Suite struct LocalLibraryTests {
    private let endpoint = URL(string: "http://192.168.1.5:8765/api/library/playback")!

    @Test func resolvesRelativeAudioWithoutRewritingTheLocalHost() throws {
        let data = Data(#"{"use_local":true,"url":"../../audio/song.flac?token=123","quality":{"label":"无损 FLAC","format":"flac"}}"#.utf8)
        let track = try #require(LocalLibraryClient.track(from: data, endpoint: endpoint))
        #expect(track.url.absoluteString == "http://192.168.1.5:8765/audio/song.flac?token=123")
        #expect(track.displayLabel == "本地曲库 · 无损 FLAC")
    }

    @Test(arguments: [
        #"{"use_local":false,"url":"/song.flac"}"#,
        #"{"use_local":"true","url":"/song.flac"}"#,
        #"{"use_local":true,"url":"file:///tmp/song.flac"}"#,
        #"{"use_local":true,"url":"https://user:password@example.com/song.flac"}"#,
        #"{"use_local":true,"url":"/song.flac","quality":{"label":" "}}"#,
    ])
    func ignoresMissesAndInvalidResults(_ json: String) {
        #expect(LocalLibraryClient.track(from: Data(json.utf8), endpoint: endpoint) == nil)
    }

    @Test func audioCachingIsOffByDefaultAndKeepsExistingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = CacheStore(root: root)
        let saved = root.appending(path: "songs/old.mp3")
        try Data([1, 2, 3]).write(to: saved)
        let remote = URL(string: "https://example.invalid/song.mp3")!
        let song = Song(id: "new", name: "New")

        #expect(await cache.cachedAudioURL(songID: "old") == nil)
        #expect(try await cache.audioURL(songID: "old", remoteURL: remote, waitForCache: true) == remote)
        #expect(try await cache.audioURL(songID: "new", remoteURL: remote, waitForCache: false) == remote)
        try await cache.saveSongMetadata(song, quality: "hq")
        #expect(await cache.cacheSize(.songs) == 3)
        #expect(await cache.cacheSize(.songMetadata) == 0)
        await cache.setAudioCachingEnabled(true)
        #expect(await cache.cachedAudioURL(songID: "old")?.standardizedFileURL.path == saved.standardizedFileURL.path)
    }
}
