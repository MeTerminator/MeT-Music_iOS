import SwiftUI

struct SettingsView: View {
  var usesNavigationStack = true
  @EnvironmentObject private var store: AppStore
  @State private var accountInputs: [MusicPlatform: String] = [:]
  @State private var pendingPlatforms: Set<MusicPlatform> = []
  @StateObject private var model = SettingsViewModel()

  private enum Page: String, CaseIterable, Identifiable {
    case account = "账户"
    case playback = "播放"
    case lyrics = "歌词"
    case cache = "缓存"
    case about = "关于"
    var id: Self { self }
    var subtitle: String {
      switch self {
      case .account: "管理你的音乐库账户"
      case .playback: "选择音质与播放方式"
      case .lyrics: "调整歌词的时间与显示大小"
      case .cache: "管理离线音频与本地存储"
      case .about: "关于 MeT-Music"
      }
    }
  }
  @State private var page: Page = .playback

  private func shows(_ item: Page) -> Bool {
    #if os(macOS)
      page == item
    #else
      true
    #endif
  }

  private let qualities = [
    "web": "标准", "hq": "高品质", "sq": "无损", "rs": "Hi-Res",
    "dts": "DTS", "q360v1": "360 Reality Audio", "q360v2": "360 高品质", "qai": "臻品母带",
  ]

  var body: some View {
    Group {
      if usesNavigationStack { NavigationStack { settingsContent } } else { settingsContent }
    }
    #if os(macOS)
      .preferredColorScheme(.dark)
    #endif
  }

  private var settingsContent: some View {
    Group {
      VStack(spacing: 0) {
        #if os(macOS)
          VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
              Text(page.rawValue).font(.system(size: 26, weight: .bold))
              Text(page.subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            Picker("设置分类", selection: $page) {
              ForEach(Page.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 28)
          .padding(.top, 24)
          .padding(.bottom, 12)
        #endif
        settingsForm
      }
      .musicNavigationTitle("设置")
      .musicNavigationBarHidden(false)
      .task { await store.refreshCacheSizes() }
      .confirmationDialog("确定退出登录？", isPresented: $model.confirmLogout, titleVisibility: .visible) {
        Button("退出登录", role: .destructive, action: store.logout)
      }
    }
  }

  private var settingsForm: some View {
    Form {
      if shows(.account) {
        ForEach(MusicPlatform.allCases) { platform in
          Section(platform.title) {
            Text(store.accountIDs[platform].map { "用户 ID：\($0)" } ?? "未登录")
              .foregroundStyle(.secondary)
            TextField(platform == .qq ? "QQ 号" : "网易云用户 ID", text: Binding(
              get: { accountInputs[platform] ?? "" }, set: { accountInputs[platform] = $0 }))
              .disabled(pendingPlatforms.contains(platform))
            if platform == .netease {
              Text("个人主页链接中 id= 后的数字。用于读取公开资料和歌单，VIP 播放取决于服务器账号权益。")
                .font(.caption).foregroundStyle(.secondary)
            }
            Button(pendingPlatforms.contains(platform) ? "登录中…" : (store.accountIDs[platform] == nil ? "登录" : "切换账号")) {
              pendingPlatforms.insert(platform)
              Task {
                if await store.login(uid: accountInputs[platform] ?? "", platform: platform) { accountInputs[platform] = "" }
                pendingPlatforms.remove(platform)
              }
            }.disabled(pendingPlatforms.contains(platform))
            if store.accountIDs[platform] != nil {
              Button("退出登录", role: .destructive) { store.logout(platform: platform) }
                .disabled(pendingPlatforms.contains(platform))
            }
          }
        }
      }
      if shows(.playback) {
        Section("播放") {
          Picker("QQ 音乐音质", selection: Binding(get: { store.soundQuality }, set: store.setQuality)) {
            ForEach(qualities.keys.sorted(), id: \.self) { key in Text(qualities[key]!).tag(key) }
          }
          Picker("网易云音乐音质", selection: Binding(get: { store.neteaseQuality }, set: { store.setQuality($0, platform: .netease) })) {
            ForEach(["standard", "higher", "exhigh", "lossless", "hires", "jyeffect", "dolby", "vivid", "jymaster", "sky"], id: \.self) { key in
              Text(["standard": "标准", "higher": "较高", "exhigh": "极高", "lossless": "无损", "hires": "Hi-Res", "jyeffect": "高清臻音", "dolby": "杜比全景声", "vivid": "臻音全景声", "jymaster": "超清母带", "sky": "沉浸环绕声"][key] ?? key).tag(key)
            }
          }
          Text("实际音质取决于歌曲、账号权益和设备。").font(.caption).foregroundStyle(.secondary)
          Picker(
            "播放模式", selection: Binding(get: { store.playbackMode }, set: store.setPlaybackMode)
          ) {
            ForEach(PlaybackMode.allCases) { mode in
              Label(mode.title, systemImage: mode.symbol).tag(mode)
            }
          }
          VStack(alignment: .leading, spacing: 12) {
            HStack {
              Text("同步修正阈值")
              Spacer()
              Text(String(format: "%.1f 秒", store.syncThresholdSeconds))
                .foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(
              value: Binding(
                get: { store.syncThresholdSeconds },
                set: {
                  store.syncThresholdSeconds = $0
                  UserDefaults.standard.set($0, forKey: "sync_threshold")
                }), in: 0.1...1, step: 0.1
            )
            .accessibilityLabel("同步修正阈值")
          }
        }
      }
      if shows(.playback) { localLibrarySection }
      if shows(.lyrics) {
        Section("歌词") {
          Toggle(
            isOn: Binding(
              get: { store.removeQRCInformation },
              set: store.setRemoveQRCInformation
            )) {
            Text("移除 QRC / YRC 歌曲信息行")
            Text("隐藏歌名、创作者、版权及推广信息，保留歌词正文。默认开启。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Stepper(
            "时间偏移：\(store.lyricOffsetMs) ms",
            value: Binding(
              get: { store.lyricOffsetMs },
              set: {
                store.lyricOffsetMs = $0
                UserDefaults.standard.set(Int($0), forKey: "lyric_offset")
              }), in: -3_000...3_000, step: 50)
          Stepper(
            "QRC / YRC / TTML 提前步进：\(store.lyricLeadMs) ms",
            value: Binding(
              get: { store.lyricLeadMs },
              set: {
                store.lyricLeadMs = $0
                UserDefaults.standard.set(Int($0), forKey: "lyric_lead")
              }), in: 0...1_000, step: 50)
          VStack(alignment: .leading) {
            Text("主歌词字号 \(Int(store.lyricFontSize))")
            Slider(
              value: Binding(
                get: { store.lyricFontSize },
                set: {
                  store.lyricFontSize = $0
                  UserDefaults.standard.set($0, forKey: "lyric_font_size")
                }), in: 22...46, step: 1)
          }
          VStack(alignment: .leading) {
            Text("翻译字号 \(Int(store.translationFontSize))")
            Slider(
              value: Binding(
                get: { store.translationFontSize },
                set: {
                  store.translationFontSize = $0
                  UserDefaults.standard.set($0, forKey: "translation_font_size")
                }), in: 11...22, step: 1)
          }
        }
      }
      if shows(.cache) {
        Section {
          Toggle("缓存音频文件", isOn: Binding(
            get: { store.audioCachingEnabled }, set: store.setAudioCachingEnabled
          ))
          NavigationLink("管理已缓存音频") { CachedAudioView() }
          ForEach(CacheStore.Category.allCases, id: \.self) { category in
            HStack {
              VStack(alignment: .leading) {
                Text(categoryTitle(category))
                Text(byteText(store.cacheSizes[category] ?? 0)).font(.caption).foregroundStyle(
                  .secondary)
              }
              Spacer()
              Button("清理", role: .destructive) { Task { await store.clearCache(category) } }
            }
          }
        } header: {
          Text("缓存")
        } footer: {
          Text("音频缓存默认关闭。关闭时直接串流并停止预下载，已缓存的音频可手动清理。")
        }
      }
      if shows(.about) {
        Section("关于") {
          LabeledContent("应用", value: "MeT-Music")
          LabeledContent("歌词引擎", value: "内置 Apple Music 风格歌词")
          LabeledContent("许可证", value: "MIT")
        }
      }

    }
    #if os(macOS)
      .formStyle(.grouped)
      .scrollContentBackground(.hidden)
      .background(.quaternary.opacity(0.3))
    #endif
  }

  private var localLibrarySection: some View {
    let settings = Binding(get: { store.localLibrarySettings }, set: store.setLocalLibrarySettings)
    return Section("本地曲库") {
      Toggle("启用本地曲库", isOn: settings.enabled)
      TextField("本地曲库 API 地址", text: settings.endpoint,
                prompt: Text("http://nas.local:8765/api/library/playback"))
        .autocorrectionDisabled()
        #if os(iOS)
        .textInputAutocapitalization(.never)
        .keyboardType(.URL)
        #endif
      if !store.localLibrarySettings.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
         store.localLibrarySettings.endpointURL == nil {
        Text("请输入包含接口路径的完整 HTTP 或 HTTPS 地址。")
          .font(.caption).foregroundStyle(.red)
      }
      Toggle("优先播放本地音质", isOn: settings.preferLocalQuality)
      Stepper("请求超时：\(store.localLibrarySettings.timeoutMs) ms",
              value: settings.timeoutMs, in: LocalLibrarySettings.timeoutRange, step: 100)
      DisclosureGroup("接入说明") {
        Text("QQ 音乐或网易云音乐取链后，会以 POST 把请求参数、云端返回的 data 和 code 及 prefer_local_quality 发给曲库。请填写可信服务的地址。")
        Text(#"命中时返回 {"use_local":true,"url":"/audio/example.flac","quality":{"label":"无损 FLAC","format":"flac"}}。未命中时返回 {"use_local":false}。"#)
        Text("修改会在下次取链时生效。曲库运行在电脑或 NAS 上时，请填写该设备的局域网地址。")
      }
      .font(.subheadline)
    }
  }

  private func categoryTitle(_ category: CacheStore.Category) -> String {
    switch category {
    case .playlists: "歌单"
    case .covers: "封面"
    case .songs: "歌曲"
    case .songMetadata: "歌曲信息"
    case .lyrics: "歌词"
    }
  }
  private func byteText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }
}

private final class SettingsViewModel: ObservableObject {
  @Published var confirmLogout = false
}
