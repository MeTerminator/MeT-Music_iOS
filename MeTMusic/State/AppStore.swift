import Combine
import Foundation

enum PlaybackMode: String, CaseIterable, Codable, Identifiable {
    case sequence, loopList, shuffle, loopSingle
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sequence: "顺序播放"
        case .loopList: "列表循环"
        case .shuffle: "随机播放"
        case .loopSingle: "单曲循环"
        }
    }
    var symbol: String {
        switch self {
        case .sequence: "arrow.right"
        case .loopList: "repeat"
        case .shuffle: "shuffle"
        case .loopSingle: "repeat.1"
        }
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published var selectedPlatform: MusicPlatform = .qq
    @Published var accountIDs: [MusicPlatform: String] = [:]
    @Published var neteaseQuality = "exhigh"
    private var accountRequest = 0
    func quality(for song: Song) -> String { song.source == .netease ? neteaseQuality : soundQuality }
    @Published var isLoggedIn = false
    @Published var qqID = ""
    @Published var nickname = "未登录"
    @Published var avatarURL = ""
    @Published var playlists: [Playlist] = []
    @Published var playlistTracks: [String: [Song]] = [:]
    @Published var loadingPlaylists = false
    @Published var loadingPlaylistIDs = Set<String>()
    private var userPlaylists: [Playlist] = []
    private var customPlaylistsByPlatform: [MusicPlatform: [Playlist]] = [:]

    @Published var queue: [Song] = []
    @Published var currentIndex = -1
    @Published var currentSong: Song?
    @Published var lyrics: [LyricLine] = []
    @Published private(set) var lyricFormat: LyricFormat = .lrc

    var effectiveLyricLeadMs: Int64 { lyricFormat.transitionLeadMs(configuredMs: lyricLeadMs) }
    @Published var ttmlAuthor: String?
    @Published var isPlayerPresented = false
    @Published var playbackMode: PlaybackMode = .sequence

    @Published var soundQuality = "hq"
    @Published var lyricOffsetMs: Int64 = 0
    @Published var lyricLeadMs: Int64 = 100
    @Published var lyricFontSize: Double = 32
    @Published var translationFontSize: Double = 16
    @Published var removeQRCInformation = true
    @Published var syncThresholdSeconds = 0.3
    @Published private var isResolvingPlayback = false

    var isPlaybackLoading: Bool {
        isResolvingPlayback || cloudFallback != nil || audio.isLoading
    }
    @Published private(set) var audioCachingEnabled = false
    @Published private(set) var localLibrarySettings = LocalLibrarySettings()
    @Published private(set) var localLibraryTrack: LocalLibraryTrack?
    @Published var cacheSizes: [CacheStore.Category: Int64] = [:]
    @Published var toast: String?

    let audio = AudioPlayer()
    let cache: CacheStore
    let api = APIClient.shared
    lazy var together = ListenTogetherStore(app: self)
    private lazy var nowPlaying = NowPlayingController(store: self)
    private var cancellables = Set<AnyCancellable>()
    private var playbackGeneration = 0
    private var standalonePlayback: Task<Void, Never>?
    @Published private var cloudFallback: Task<Void, Never>?
    private var cacheSettingTask: Task<Void, Never>?
    private var accurateSeekGeneration = 0
    private var activeSeek: Task<Void, Never>?
    private var requestedSeekTargetMs: Int64?
    private var seekResumesPlayback = false
    private var toastTask: Task<Void, Never>?
    private let defaults = UserDefaults.standard

    init() {
        let caching = UserDefaults.standard.bool(forKey: "audio_caching_enabled")
        cache = CacheStore(audioCachingEnabled: caching)
        audioCachingEnabled = caching
        restoreSettings()
        restorePlayback()
        bindPlayer()
        _ = nowPlaying
        if qqID.isEmpty, accountIDs[.netease] != nil { selectPlatform(.netease) }
        rebuildPlaylists()
        if !qqID.isEmpty {
            isLoggedIn = true
            Task { await loadUserPlaylists() }
        }
        Task { await refreshCacheSizes() }
    }

    func selectPlatform(_ platform: MusicPlatform) {
        accountRequest += 1
        selectedPlatform = platform
        qqID = accountIDs[platform] ?? ""
        isLoggedIn = !qqID.isEmpty
        nickname = defaults.string(forKey: "\(platform.rawValue)_nickname") ?? (qqID.isEmpty ? "未登录" : qqID)
        avatarURL = defaults.string(forKey: "\(platform.rawValue)_avatar") ?? ""
        userPlaylists = []
        loadingPlaylists = false
        rebuildPlaylists()
        Task { await loadUserPlaylists() }
    }

    func login(qq: String) async -> Bool { await login(uid: qq, platform: selectedPlatform) }

    func login(uid: String, platform: MusicPlatform) async -> Bool {
        let value = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            showToast("请输入有效的数字用户 ID"); return false
        }
        do {
            let response = try await api.userPlaylists(uid: value, platform: platform)
            guard (response.code ?? 200) == 200, response.username?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                showToast("没有找到该用户的公开资料和歌单"); return false
            }
            let lists = response.playlist.map { var list = $0; list.source = platform; return list }
            try? await cache.savePlaylists(lists, uid: platform.key(value))
            defaults.set(value, forKey: platform == .qq ? "qq_id" : "netease_id")
            defaults.set(response.username ?? value, forKey: "\(platform.rawValue)_nickname")
            defaults.set(response.avatarUrl ?? "", forKey: "\(platform.rawValue)_avatar")
            accountIDs[platform] = value
            selectPlatform(platform)
            showToast("登录成功")
            return true
        } catch {
            showToast("登录失败：\(error.localizedDescription)")
            return false
        }
    }

    func logout() { logout(platform: selectedPlatform) }
    func logout(platform: MusicPlatform) {
        defaults.removeObject(forKey: platform == .qq ? "qq_id" : "netease_id")
        defaults.removeObject(forKey: "\(platform.rawValue)_nickname")
        defaults.removeObject(forKey: "\(platform.rawValue)_avatar")
        accountIDs[platform] = nil
        if selectedPlatform == platform { selectPlatform(platform) }
    }

    func loadUserPlaylists() async {
        let platform = selectedPlatform
        let uid = qqID
        guard !uid.isEmpty else { return }
        accountRequest += 1
        let request = accountRequest
        loadingPlaylists = true
        defer { if request == accountRequest { loadingPlaylists = false } }
        if let cached = await cache.playlists(uid: platform.key(uid)), request == accountRequest {
            userPlaylists = cached.map { var list = $0; list.source = platform; return list }
            rebuildPlaylists()
        }
        do {
            let response = try await api.userPlaylists(uid: uid, platform: platform)
            let lists = response.playlist.map { var list = $0; list.source = platform; return list }
            try? await cache.savePlaylists(lists, uid: platform.key(uid))
            guard request == accountRequest else { return }
            userPlaylists = lists
            rebuildPlaylists()
            nickname = response.username ?? uid
            avatarURL = response.avatarUrl ?? ""
        } catch {
            if request == accountRequest, userPlaylists.isEmpty { showToast("载入歌单失败：\(error.localizedDescription)") }
        }
    }

    func isCustomPlaylist(_ playlist: Playlist) -> Bool {
        customPlaylistsByPlatform[playlist.source]?.contains(where: { $0.id == playlist.id }) ?? false
    }

    @discardableResult
    func addCustomPlaylist(id: String) async -> Bool {
        let value = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            showToast("请输入有效的数字歌单 ID")
            return false
        }
        let platform = selectedPlatform
        if (customPlaylistsByPlatform[platform] ?? []).contains(where: { $0.id == value })
            || userPlaylists.contains(where: { $0.id == value }) {
            showToast("该歌单已在列表中")
            return true
        }
        loadingPlaylists = true
        defer { loadingPlaylists = false }
        do {
            let response = try await api.playlistDetail(id: value, platform: platform)
            var playlist = response.playlist
            if playlist.id.isEmpty { playlist.id = value }
            playlist.source = platform
            var custom = customPlaylistsByPlatform[platform] ?? []
            custom.removeAll { $0.id == playlist.id }
            custom.insert(playlist, at: 0)
            customPlaylistsByPlatform[platform] = custom
            saveCustomPlaylists(for: platform)
            if selectedPlatform == platform {
                rebuildPlaylists()
            }
            showToast("已添加歌单：\(playlist.name)")
            return true
        } catch {
            showToast("添加歌单失败：\(error.localizedDescription)")
            return false
        }
    }

    func removeCustomPlaylist(_ playlist: Playlist) {
        let platform = playlist.source
        guard var custom = customPlaylistsByPlatform[platform] else { return }
        custom.removeAll { $0.id == playlist.id }
        customPlaylistsByPlatform[platform] = custom
        saveCustomPlaylists(for: platform)
        if selectedPlatform == platform {
            rebuildPlaylists()
        }
        showToast("已移除歌单：\(playlist.name)")
    }

    private func rebuildPlaylists() {
        let custom = customPlaylistsByPlatform[selectedPlatform] ?? []
        var seen = Set<String>()
        var merged: [Playlist] = []
        for list in custom + userPlaylists {
            var item = list
            item.source = selectedPlatform
            if seen.insert(item.cacheKey).inserted {
                merged.append(item)
            }
        }
        playlists = merged
    }

    private func saveCustomPlaylists(for platform: MusicPlatform) {
        let key = "custom_playlists_\(platform.rawValue)"
        let list = customPlaylistsByPlatform[platform] ?? []
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: key)
        }
    }

    func tracks(for playlist: Playlist, refresh: Bool = false) async -> [Song] {
        if !refresh, let existing = playlistTracks[playlist.cacheKey] { return existing }
        loadingPlaylistIDs.insert(playlist.cacheKey)
        defer { loadingPlaylistIDs.remove(playlist.cacheKey) }
        if !refresh, let cached = await cache.tracks(playlistID: playlist.cacheKey) { playlistTracks[playlist.cacheKey] = cached }
        do {
            let response = try await api.playlistTracks(id: playlist.id, platform: playlist.source)
            playlistTracks[playlist.cacheKey] = response.songs.map { var song = $0; song.source = playlist.source; return song }
            try? await cache.saveTracks(playlistTracks[playlist.cacheKey] ?? [], playlistID: playlist.cacheKey)
        } catch {
            if playlistTracks[playlist.cacheKey] == nil { showToast("载入歌曲失败：\(error.localizedDescription)") }
        }
        return playlistTracks[playlist.cacheKey] ?? []
    }

    func playPlaylist(_ songs: [Song], from index: Int) {
        guard songs.indices.contains(index) else { return }
        if together.isInRoom { together.addSong(songs[index]); showToast("已添加到一起听播放列表"); return }
        queue = songs
        play(at: index)
    }

    func play(at index: Int) {
        guard queue.indices.contains(index) else { return }
        audio.stop()
        currentIndex = index
        currentSong = queue[index]
        startStandalone(queue[index], startPositionMs: 0)
    }

    func togglePlayback() {
        guard !isPlaybackLoading else { return }
        if together.isInRoom { together.sendPlayOrPause(); return }
        audio.isPlaying ? pause() : resume()
    }
    func pause() {
        // A running seek transaction resumes playback when it finishes, so
        // pausing during one has to cancel that rather than be overridden.
        seekResumesPlayback = false
        audio.pause()
    }
    func resume() {
        // The loaded item is still at the pre-seek position while a transaction
        // runs, so playing it now would start audio somewhere the user left.
        if activeSeek != nil { seekResumesPlayback = true; return }
        guard !isPlaybackLoading else { return }
        if audio.isReady { audio.resume() }
        else if let currentSong { startStandalone(currentSong) }
    }

    func next(auto: Bool = false) {
        if together.isInRoom { if !auto { together.send(action: "next") }; return }
        guard !queue.isEmpty else { return }
        var next = currentIndex
        switch playbackMode {
        case .sequence:
            next += 1
            if next >= queue.count { if auto { audio.stop(); return }; next = 0 }
        case .loopList: next = (next + 1) % queue.count
        case .loopSingle: if !auto { next = (next + 1) % queue.count }
        case .shuffle: next = randomIndex(excluding: currentIndex)
        }
        play(at: next)
    }

    func previous() {
        if together.isInRoom { together.send(action: "prev"); return }
        guard !queue.isEmpty else { return }
        let previous = playbackMode == .shuffle ? randomIndex(excluding: currentIndex) : (currentIndex - 1 + queue.count) % queue.count
        play(at: previous)
    }

    /// Seeks in one deliberate, sequential transaction: playback pauses, the
    /// current media seeks directly without waiting for a full download, and then
    /// playback resume.
    ///
    /// Only one transaction runs at a time. Tapping lyrics repeatedly retargets
    /// the running one instead of starting a second move, so the player is
    /// never chasing two positions at once and audio always ends up at the
    /// lyric that was tapped last.
    func seek(to milliseconds: Int64) async {
        if together.isInRoom { together.seek(toSeconds: Double(milliseconds) / 1_000); return }
        requestSeek(to: milliseconds)
        await activeSeek?.value
    }

    private func requestSeek(to milliseconds: Int64) {
        // The requested position is published straight away, so the lyric that
        // was tapped lights up while the transaction runs.
        audio.pinSeekTarget(milliseconds)
        requestedSeekTargetMs = milliseconds
        guard activeSeek == nil else { return }
        // Captured before the first pause of a burst of taps, so a later tap
        // cannot conclude that playback was already stopped.
        seekResumesPlayback = audio.isPlaying
        audio.pause()
        accurateSeekGeneration += 1
        let request = accurateSeekGeneration
        let generation = playbackGeneration
        activeSeek = Task { @MainActor [weak self] in
            defer {
                // An old song's completion cannot clear a newer seek task.
                if let self, request == accurateSeekGeneration { activeSeek = nil }
            }
            var applied: Int64?
            while let self {
                guard !Task.isCancelled, request == accurateSeekGeneration, generation == playbackGeneration else { return }
                guard let target = takeRequestedSeekTarget(applied: applied) else { break }
                applied = await applySeek(to: target) ? target : nil
            }
            guard let self, request == accurateSeekGeneration, generation == playbackGeneration else { return }
            // Every tap pins its target, including one this transaction already
            // reached, so the last pin is always released here.
            audio.releaseSeekPin()
            if seekResumesPlayback { audio.resume() }
            savePlayback()
        }
    }

    /// Returns the position the transaction still has to move to, skipping a
    /// repeat of the position it already reached — tapping the same lyric again
    /// must not seek again.
    private func takeRequestedSeekTarget(applied: Int64?) -> Int64? {
        guard let target = requestedSeekTargetMs else { return nil }
        requestedSeekTargetMs = nil
        return target == applied ? nil : target
    }

    /// Returns whether playback ended up at `target`, so a repeat tap on the
    /// same lyric does not move it again.
    @discardableResult
    private func applySeek(to target: Int64) async -> Bool {
        audio.pause()
        return await audio.seekExactly(to: target)
    }

    func remotePlay() {
        if together.isInRoom { together.send(action: "play") } else { resume() }
    }

    func remotePause() {
        if together.isInRoom { together.send(action: "pause") } else { pause() }
    }

    func setPlaybackMode(_ mode: PlaybackMode) {
        playbackMode = mode
        defaults.set(mode.rawValue, forKey: "playback_mode")
    }
    func cyclePlaybackMode() {
        let modes = PlaybackMode.allCases
        setPlaybackMode(modes[(modes.firstIndex(of: playbackMode)! + 1) % modes.count])
    }

    func setQuality(_ quality: String) { setQuality(quality, platform: .qq) }
    func setQuality(_ quality: String, platform: MusicPlatform) {
        let position = audio.positionMs
        if platform == .qq { soundQuality = quality } else { neteaseQuality = quality }
        defaults.set(quality, forKey: platform == .qq ? "sound_quality" : "netease_sound_quality")
        if let currentSong, currentSong.source == platform, !together.isInRoom { startStandalone(currentSong, startPositionMs: position) }
    }

    func setAudioCachingEnabled(_ enabled: Bool) {
        audioCachingEnabled = enabled
        defaults.set(enabled, forKey: "audio_caching_enabled")
        let previous = cacheSettingTask
        cacheSettingTask = Task { [cache] in
            await previous?.value
            await cache.setAudioCachingEnabled(enabled)
        }
    }

    func setLocalLibrarySettings(_ settings: LocalLibrarySettings) {
        localLibrarySettings = settings
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: "local_library_settings") }
    }

    func refreshCacheSizes() async {
        var values: [CacheStore.Category: Int64] = [:]
        for category in CacheStore.Category.allCases { values[category] = await cache.cacheSize(category) }
        cacheSizes = values
    }
    func clearCache(_ category: CacheStore.Category) async {
        do { try await cache.clear(category); await refreshCacheSizes(); showToast("缓存已清理") }
        catch { showToast("清理失败：\(error.localizedDescription)") }
    }

    func setRemoveQRCInformation(_ enabled: Bool) {
        removeQRCInformation = enabled
        defaults.set(enabled, forKey: "remove_qrc_song_info")
        guard let song = currentSong else { return }
        Task {
            let result = await loadLyricResult(for: song)
            apply(result, to: song)
        }
    }

    func showToast(_ text: String) {
        toastTask?.cancel()
        toast = text
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { toast = nil }
        }
    }

    func loadLyrics(for song: Song) async -> [LyricLine] {
        await loadLyricResult(for: song).lines
    }

    private struct LyricLoadResult {
        var lines: [LyricLine]
        var author: String?
        var format: LyricFormat
    }

    private func loadOrdinaryLyricResult(for song: Song) async -> LyricLoadResult {
        var ordinary = await cache.lyric(songID: song.cacheKey)
        if ordinary == nil {
            ordinary = try? await api.lyric(id: song.id, platform: song.source)
            if let ordinary { try? await cache.saveLyric(ordinary, songID: song.cacheKey) }
        }
        guard let ordinary else { return .init(lines: [], author: nil, format: .lrc) }
        let parsed = OrdinaryLyricParser.parseWithFormat(ordinary, removeQRCInformation: removeQRCInformation, song: song)
        return .init(lines: parsed.lines, author: nil, format: parsed.format)
    }

    private func loadTTMLLyricResult(for song: Song, fallback: LyricLoadResult) async -> LyricLoadResult {
        do {
            let response = try await api.ttml(mid: song.lyricMid, platform: song.source)
            guard response.status == "success", let content = response.content, !content.isEmpty else {
                return fallback
            }
            let result = try TTMLParser.parseAMLL(content)
            guard !result.lines.isEmpty else { return fallback }
            let author = result.metadata["ttmlAuthorGithubLogin"]?
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .reduce(into: [String]()) { values, value in if !values.contains(value) { values.append(value) } }
                .joined(separator: "、")
            return .init(lines: result.lines, author: author?.isEmpty == false ? author : nil, format: .ttml)
        } catch { return fallback }
    }

    private func loadLyricResult(for song: Song) async -> LyricLoadResult {
        let ordinary = await loadOrdinaryLyricResult(for: song)
        return await loadTTMLLyricResult(for: song, fallback: ordinary)
    }

    private func apply(_ result: LyricLoadResult, to song: Song) {
        guard currentSong?.cacheKey == song.cacheKey else { return }
        lyricFormat = result.format
        lyrics = result.lines
        ttmlAuthor = result.author
        if let author = result.author { showToast("TTML 作者：\(author)") }
    }

    private func startStandalone(_ song: Song, startPositionMs: Int64? = nil) {
        clearStandaloneStreamingSource()
        let generation = playbackGeneration
        audio.stop()
        lyrics = []
        lyricFormat = .lrc
        ttmlAuthor = nil
        isResolvingPlayback = true
        let quality = self.quality(for: song)
        let librarySettings = localLibrarySettings
        standalonePlayback = Task { [self] in
            defer {
                if generation == playbackGeneration { isResolvingPlayback = false }
            }
            do {
                let local = await lookupLocalTrack(for: song, quality: quality, settings: librarySettings)
                try Task.checkCancellation()
                let playbackURL: URL
                if let local {
                    playbackURL = local.url
                } else {
                    playbackURL = try await cloudPlaybackURL(for: song, quality: quality)
                }
                guard generation == playbackGeneration, currentSong?.cacheKey == song.cacheKey else { return }
                let start = startPositionMs ?? restoredPosition(for: song)
                localLibraryTrack = local
                if local != nil {
                    audio.play(url: playbackURL, startPositionMs: start) { [weak self] position, shouldPlay in
                        self?.recoverFromLocalTrack(
                            song, quality: quality, generation: generation, position: position, shouldPlay: shouldPlay
                        )
                    }
                } else {
                    audio.play(url: playbackURL, startPositionMs: start)
                    try? await cache.saveSongMetadata(song, quality: quality)
                }
                if generation == playbackGeneration { isResolvingPlayback = false }
                if let cover = song.bestCoverURL { Task { _ = try? await cache.coverData(remoteURL: cover) } }
                let ordinary = await loadOrdinaryLyricResult(for: song)
                guard generation == playbackGeneration else { return }
                apply(ordinary, to: song)
                let ttml = await loadTTMLLyricResult(for: song, fallback: ordinary)
                guard generation == playbackGeneration else { return }
                apply(ttml, to: song)
                savePlayback()
                preloadNext()
            } catch {
                guard generation == playbackGeneration, !Task.isCancelled else { return }
                isResolvingPlayback = false
                showToast("播放失败：\(error.localizedDescription)")
                next(auto: true)
            }
        }
    }

    private func lookupLocalTrack(for song: Song, quality: String, settings: LocalLibrarySettings) async -> LocalLibraryTrack? {
        guard settings.enabled, let endpoint = settings.endpointURL,
              let metadata = try? await api.songPlaybackMetadata(
                id: song.id, quality: quality, platform: song.source, preferLocalQuality: settings.preferLocalQuality
              ), !Task.isCancelled else { return nil }
        if let cloudURL = metadata.cloudURL {
            await cache.setRemoteURL(cloudURL, songID: song.cacheKey, quality: quality)
        }
        guard !Task.isCancelled else { return nil }
        return await LocalLibraryClient.lookup(endpoint: endpoint, body: metadata.requestBody, timeoutMs: settings.timeoutMs)
    }

    func cloudPlaybackURL(for song: Song, quality: String) async throws -> URL {
        await cacheSettingTask?.value
        try Task.checkCancellation()
        if let cached = await cache.cachedAudioURL(songID: song.audioKey(quality)) { return cached }
        let remote: URL
        if let cached = await cache.remoteURL(songID: song.cacheKey, quality: quality) {
            remote = cached
        } else {
            remote = try await api.songURL(id: song.id, quality: quality, platform: song.source)
            await cache.setRemoteURL(remote, songID: song.cacheKey, quality: quality)
        }
        try Task.checkCancellation()
        return try await cache.audioURL(songID: song.audioKey(quality), remoteURL: remote, waitForCache: false)
    }

    private func recoverFromLocalTrack(_ song: Song, quality: String, generation: Int,
                                       position: Int64, shouldPlay: Bool) {
        guard generation == playbackGeneration, localLibraryTrack != nil else { return }
        localLibraryTrack = nil
        let resumePlayback = activeSeek == nil ? shouldPlay : seekResumesPlayback
        accurateSeekGeneration += 1
        activeSeek?.cancel()
        activeSeek = nil
        requestedSeekTargetMs = nil
        seekResumesPlayback = false
        cloudFallback = Task {
            defer { if generation == playbackGeneration { cloudFallback = nil } }
            do {
                let url = try await cloudPlaybackURL(for: song, quality: quality)
                guard generation == playbackGeneration else { return }
                audio.play(url: url, autoPlay: resumePlayback, startPositionMs: position)
                try? await cache.saveSongMetadata(song, quality: quality)
            } catch {
                guard generation == playbackGeneration, !Task.isCancelled else { return }
                showToast("播放失败：\(error.localizedDescription)")
                next(auto: true)
            }
        }
    }

    func playTogether(song: Song, url: URL, positionMs: Int64, isPlaying: Bool) async {
        clearStandaloneStreamingSource()
        let generation = playbackGeneration
        currentSong = song
        lyrics = []
        lyricFormat = .lrc
        ttmlAuthor = nil
        audio.play(url: url, autoPlay: isPlaying, startPositionMs: positionMs)
        let lyricResult = await loadLyricResult(for: song)
        guard generation == playbackGeneration else { return }
        apply(lyricResult, to: song)
    }

    private func preloadNext() {
        guard let song = nextSongCandidate() else { return }
        let soundQuality = quality(for: song)
        Task {
            if let cover = song.bestCoverURL { _ = try? await cache.coverData(remoteURL: cover) }
            if audioCachingEnabled, !(localLibrarySettings.enabled && localLibrarySettings.endpointURL != nil) {
                _ = try? await cloudPlaybackURL(for: song, quality: soundQuality)
            }
            _ = await loadLyrics(for: song)
        }
    }

    private func nextSongCandidate() -> Song? {
        guard !queue.isEmpty, queue.indices.contains(currentIndex) else { return nil }
        return queue[(currentIndex + 1) % queue.count]
    }
    private func randomIndex(excluding index: Int) -> Int {
        guard queue.count > 1 else { return 0 }
        var value = Int.random(in: queue.indices)
        while value == index { value = Int.random(in: queue.indices) }
        return value
    }

    private func bindPlayer() {
        audio.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        audio.onPlaybackComplete = { [weak self] in self?.next(auto: true) }
        audio.onPlaybackFailure = { [weak self] message in self?.showToast(message) }
        audio.$positionMs
            .combineLatest(audio.$isPlaying, audio.$durationMs)
            .throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] position, playing, duration in
                guard let self else { return }
                nowPlaying.update(song: currentSong, playing: playing, positionMs: position, durationMs: duration)
            }.store(in: &cancellables)
        audio.$isPlaying.dropFirst().sink { [weak self] _ in self?.savePlayback() }.store(in: &cancellables)
    }

    func clearStandaloneStreamingSource() {
        playbackGeneration += 1
        standalonePlayback?.cancel()
        standalonePlayback = nil
        cloudFallback?.cancel()
        cloudFallback = nil
        localLibraryTrack = nil
        isResolvingPlayback = false
        accurateSeekGeneration += 1
        activeSeek?.cancel()
        activeSeek = nil
        requestedSeekTargetMs = nil
        seekResumesPlayback = false
    }

    private func restoreSettings() {
        if let data = defaults.data(forKey: "local_library_settings"),
           var settings = try? JSONDecoder().decode(LocalLibrarySettings.self, from: data) {
            let range = LocalLibrarySettings.timeoutRange
            settings.timeoutMs = min(max(settings.timeoutMs, range.lowerBound), range.upperBound)
            localLibrarySettings = settings
        }
        neteaseQuality = defaults.string(forKey: "netease_sound_quality") ?? "exhigh"
        for platform in MusicPlatform.allCases {
            if let uid = defaults.string(forKey: platform == .qq ? "qq_id" : "netease_id"), !uid.isEmpty { accountIDs[platform] = uid }
            if let data = defaults.data(forKey: "custom_playlists_\(platform.rawValue)"),
               let decoded = try? JSONDecoder().decode([Playlist].self, from: data) {
                customPlaylistsByPlatform[platform] = decoded.map { var item = $0; item.source = platform; return item }
            }
        }
        soundQuality = defaults.string(forKey: "sound_quality") ?? "hq"
        playbackMode = PlaybackMode(rawValue: defaults.string(forKey: "playback_mode") ?? "") ?? .sequence
        lyricOffsetMs = Int64(defaults.integer(forKey: "lyric_offset"))
        lyricLeadMs = defaults.object(forKey: "lyric_lead") == nil ? 100 : Int64(defaults.integer(forKey: "lyric_lead"))
        lyricFontSize = defaults.object(forKey: "lyric_font_size") == nil ? 32 : defaults.double(forKey: "lyric_font_size")
        translationFontSize = defaults.object(forKey: "translation_font_size") == nil ? 16 : defaults.double(forKey: "translation_font_size")
        removeQRCInformation = defaults.object(forKey: "remove_qrc_song_info") == nil ? true : defaults.bool(forKey: "remove_qrc_song_info")
        syncThresholdSeconds = defaults.object(forKey: "sync_threshold") == nil ? 0.3 : defaults.double(forKey: "sync_threshold")
        qqID = defaults.string(forKey: "qq_id") ?? ""
        nickname = defaults.string(forKey: "nickname") ?? (qqID.isEmpty ? "未登录" : qqID)
        avatarURL = defaults.string(forKey: "avatar_url") ?? ""
    }

    private func restorePlayback() {
        guard let data = defaults.data(forKey: "playback_queue"),
              let restored = try? JSONDecoder().decode([Song].self, from: data) else { return }
        let index = defaults.integer(forKey: "playback_index")
        guard restored.indices.contains(index) else { return }
        queue = restored; currentIndex = index; currentSong = restored[index]
        Task {
            let result = await loadLyricResult(for: restored[index])
            apply(result, to: restored[index])
        }
    }
    private func restoredPosition(for song: Song) -> Int64 {
        guard defaults.string(forKey: "playback_song_id") == song.cacheKey else { return 0 }
        let value = Int64(defaults.integer(forKey: "playback_position"))
        defaults.set(0, forKey: "playback_position")
        return value
    }
    private func savePlayback() {
        if let data = try? JSONEncoder().encode(queue) { defaults.set(data, forKey: "playback_queue") }
        defaults.set(currentIndex, forKey: "playback_index")
        defaults.set(currentSong?.cacheKey, forKey: "playback_song_id")
        defaults.set(Int(audio.positionMs), forKey: "playback_position")
    }
}
