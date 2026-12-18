import Foundation
import AVFoundation
import MediaPlayer

/// 再生の中心。AVQueuePlayer に「1番の終わり」で止まる曲を先読みで積んでおき、
/// 画面ロック中でもOSが自動で次の曲へ進めるようにする。
@MainActor
final class PlayerEngine: ObservableObject {
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var listName = ""
    @Published private(set) var order: [Int] = []
    @Published private(set) var position = 0          // order 内の位置
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var status = ""
    @Published private(set) var isLoadingList = false
    @Published var shuffle = false {
        didSet { guard shuffle != oldValue else { return }; reshuffle(); save() }
    }
    @Published var settings = PlayerSettings() {
        didSet { guard settings != oldValue else { return }; save(); refreshEndTimes() }
    }
    @Published private(set) var overrides: [String: Double] = [:]

    private let player = AVQueuePlayer()
    private var itemPosition: [ObjectIdentifier: Int] = [:]
    private var generation = 0
    private var wantsPlay = false
    private var observers: [NSKeyValueObservation] = []
    private var timeObserver: Any?
    private var lastNowPlayingUpdate = Date.distantPast
    private var chorusTask: Task<Void, Never>?

    init() {
        load()
        configureAudioSession()
        configureObservers()
        configureRemoteCommands()
        fillMissingInfo()
    }

    // MARK: - 現在の曲

    var currentIndex: Int? { order.indices.contains(position) ? order[position] : nil }
    var currentTrack: Track? { currentIndex.map { tracks[$0] } }

    func endInfo(for track: Track) -> EndInfo {
        if let o = overrides[track.id] { return EndInfo(seconds: o, source: "調整済み", isManual: true) }
        if let m = track.manualEnd { return EndInfo(seconds: m, source: "リストで指定", isManual: true) }
        if let e = track.chorusEnd { return EndInfo(seconds: e + settings.tail, source: "Songleのサビ情報", isManual: false) }
        if !track.songleChecked { return EndInfo(seconds: nil, source: "サビ情報を取得中", isManual: false) }
        return EndInfo(seconds: settings.fallback, source: "サビ情報なし(固定の長さ)", isManual: true)
    }

    // MARK: - 操作

    func togglePlay() {
        if isPlaying {
            wantsPlay = false
            player.pause()
        } else if player.currentItem == nil {
            play(at: position)
        } else {
            wantsPlay = true
            player.play()
        }
    }

    func next() {
        guard !order.isEmpty else { return }
        if player.items().count > 1 {
            wantsPlay = true
            player.advanceToNextItem()
            player.play()
        } else {
            play(at: position + 1)
        }
    }

    func previous() {
        guard !order.isEmpty else { return }
        if currentTime > 3, player.currentItem != nil {
            player.seek(to: .zero)
        } else {
            play(at: position - 1)
        }
    }

    func playTrack(index: Int) {
        guard let pos = order.firstIndex(of: index) else { return }
        play(at: pos)
    }

    /// 指定位置から再生をやり直す(キューを作り直す)
    func play(at pos: Int) {
        guard !order.isEmpty else { return }
        generation += 1
        let gen = generation
        wantsPlay = true
        player.pause()
        player.removeAllItems()
        itemPosition.removeAll()
        position = wrap(pos)
        currentTime = 0
        status = "読み込み中…"
        save()
        Task {
            guard await enqueue(from: position, generation: gen) else { return }
            guard gen == generation else { return }
            player.play()
            await ensureLookahead(generation: gen)
        }
    }

    func adjustEnd(by delta: Double) {
        guard let t = currentTrack else { return }
        let base = endInfo(for: t).seconds ?? settings.fallback
        setOverride(max(5, base + delta), for: t.id)
    }

    func endHere() {
        guard let t = currentTrack, currentTime > 5 else { return }
        setOverride(currentTime, for: t.id)
    }

    func resetEnd() {
        guard let t = currentTrack else { return }
        setOverride(nil, for: t.id)
    }

    private func setOverride(_ value: Double?, for id: String) {
        overrides[id] = value
        save()
        refreshEndTimes()
    }

    // MARK: - リスト

    func loadBundled() {
        replaceList(BundledList.tracks, name: BundledList.name)
    }

    func loadPasted(_ text: String) -> Int {
        let list = TextParsing.parseIDs(text)
        guard !list.isEmpty else { return 0 }
        replaceList(list, name: "貼り付けたリスト(\(list.count)曲)")
        return list.count
    }

    func loadMylist(_ input: String) async throws -> Int {
        guard let id = TextParsing.mylistID(input) else { throw NicoError.notPlayable("マイリストIDが読み取れません") }
        isLoadingList = true
        defer { isLoadingList = false }
        let result = try await NiconicoClient.shared.mylist(id)
        guard !result.tracks.isEmpty else { return 0 }
        // 同梱データにある曲はサビ情報を流用する
        let known = Dictionary(BundledList.tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let merged = result.tracks.map { t -> Track in
            guard let k = known[t.id] else { return t }
            var m = t; m.chorusStart = k.chorusStart; m.chorusEnd = k.chorusEnd; m.songleChecked = true
            return m
        }
        replaceList(merged, name: result.name)
        return merged.count
    }

    func exportText() -> String {
        tracks.map { t in
            if let o = overrides[t.id] ?? t.manualEnd { return "\(t.id) \(TextParsing.time(o))" }
            return t.id
        }.joined(separator: "\n")
    }

    private func replaceList(_ list: [Track], name: String) {
        generation += 1
        wantsPlay = false
        player.pause()
        player.removeAllItems()
        itemPosition.removeAll()
        tracks = list
        listName = name
        position = 0
        currentTime = 0
        status = ""
        makeOrder()
        save()
        fillMissingInfo()
        updateNowPlaying(force: true)
    }

    private func makeOrder() {
        order = Array(tracks.indices)
        if shuffle { order.shuffle() }
    }

    private func reshuffle() {
        let cur = currentIndex
        makeOrder()
        if let cur, let p = order.firstIndex(of: cur) {
            if shuffle { order.swapAt(0, p); position = 0 } else { position = p }
        }
        // 再生中なら、今の曲はそのままで次の曲以降を積み直す
        let current = player.currentItem
        for item in player.items() where item !== current { player.remove(item) }
        if let current { itemPosition = [ObjectIdentifier(current): position] }
        if current != nil {
            let gen = generation
            Task { await ensureLookahead(generation: gen) }
        }
    }

    /// サビ情報やタイトルが無い曲をSongleから埋める
    private func fillMissingInfo() {
        chorusTask?.cancel()
        let targets = tracks.indices.filter { !tracks[$0].songleChecked }
        guard !targets.isEmpty else { return }
        chorusTask = Task {
            for i in targets {
                if Task.isCancelled { return }
                await fillInfo(index: i)
            }
            save()
        }
    }

    private func fillInfo(index i: Int) async {
        guard tracks.indices.contains(i), !tracks[i].songleChecked else { return }
        let id = tracks[i].id
        async let chorus = SongleClient.firstChorus(videoID: id)
        async let title = SongleClient.title(videoID: id)
        let c = await chorus
        let t = await title
        guard tracks.indices.contains(i), tracks[i].id == id else { return }
        if let c { tracks[i].chorusStart = c.start; tracks[i].chorusEnd = c.end }
        if let t, tracks[i].title == id { tracks[i].title = t }
        tracks[i].songleChecked = true
        refreshEndTimes()
    }

    // MARK: - キュー

    private func wrap(_ p: Int) -> Int {
        guard !order.isEmpty else { return 0 }
        return ((p % order.count) + order.count) % order.count
    }

    /// pos の曲を用意してキューに積む。失敗した曲は飛ばして次を試す
    @discardableResult
    private func enqueue(from pos: Int, generation gen: Int) async -> Bool {
        var p = wrap(pos)
        for _ in 0..<min(order.count, 8) {
            guard gen == generation else { return false }
            let index = order[p]
            do {
                let item = try await makeItem(index: index)
                guard gen == generation else { return false }
                player.insert(item, after: player.items().last)
                itemPosition[ObjectIdentifier(item)] = p
                if player.items().count == 1 { status = "" }
                return true
            } catch {
                guard gen == generation else { return false }
                tracks[index].unplayable = true
                status = "\(tracks[index].title): \(error.localizedDescription)"
                p = wrap(p + 1)
            }
        }
        return false
    }

    private func makeItem(index: Int) async throws -> AVPlayerItem {
        if !tracks[index].songleChecked && tracks[index].manualEnd == nil && overrides[tracks[index].id] == nil {
            await fillInfo(index: index)
        }
        let id = tracks[index].id
        let info = try await NiconicoClient.shared.stream(for: id)
        if tracks.indices.contains(index), tracks[index].id == id {
            if let t = info.title, tracks[index].title != t { tracks[index].title = t }
            tracks[index].unplayable = false
        }
        var options: [String: Any] = [AVURLAssetHTTPCookiesKey: info.cookies]
        let header = HTTPCookie.requestHeaderFields(with: info.cookies)
        if !header.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = header }
        let asset = AVURLAsset(url: info.url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 20
        if let end = endInfo(for: tracks[index]).seconds {
            item.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600)
        }
        return item
    }

    /// 今の曲の次の曲を常に1曲先読みしておく
    private func ensureLookahead(generation gen: Int) async {
        guard gen == generation, order.count > 1 else { return }
        let items = player.items()
        guard items.count < 2, let last = items.last, let lastPos = itemPosition[ObjectIdentifier(last)] else { return }
        await enqueue(from: lastPos + 1, generation: gen)
    }

    private func refreshEndTimes() {
        for item in player.items() {
            guard let p = itemPosition[ObjectIdentifier(item)], order.indices.contains(p) else { continue }
            if let end = endInfo(for: tracks[order[p]]).seconds {
                item.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600)
            }
        }
        updateNowPlaying(force: true)
    }

    // MARK: - 監視

    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default)
        try? s.setActive(true)
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let opts = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self, raw == AVAudioSession.InterruptionType.ended.rawValue else { return }
                if AVAudioSession.InterruptionOptions(rawValue: opts).contains(.shouldResume), self.wantsPlay {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self.player.play()
                }
            }
        }
    }

    private func configureObservers() {
        observers.append(player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.currentItemChanged() }
        })
        observers.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = playing
                self.updateNowPlaying(force: true)
            }
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
            Task { @MainActor in self?.tick(t.seconds) }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.wantsPlay else { return }
                self.status = "再生が途切れたので次の曲へ進みます"
                self.next()
            }
        }
    }

    private func currentItemChanged() {
        player.volume = 1
        guard let item = player.currentItem else {
            // キューが空になった(先読みが間に合わなかった)ら次の曲から作り直す
            if wantsPlay, !order.isEmpty, generation > 0 { play(at: position + 1) }
            return
        }
        if let p = itemPosition[ObjectIdentifier(item)] { position = p }
        currentTime = 0
        save()
        updateNowPlaying(force: true)
        let gen = generation
        Task { await ensureLookahead(generation: gen) }
    }

    private func tick(_ t: Double) {
        guard t.isFinite, player.currentItem != nil else { return }
        currentTime = t
        if let track = currentTrack, let end = endInfo(for: track).seconds, settings.fade > 0 {
            let remain = end - t
            player.volume = remain < settings.fade ? Float(max(0, remain / settings.fade)) : 1
        } else {
            player.volume = 1
        }
        updateNowPlaying(force: false)
    }

    // MARK: - ロック画面

    private func configureRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in Task { @MainActor in if self?.isPlaying == false { self?.togglePlay() } }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in if self?.isPlaying == true { self?.togglePlay() } }; return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.togglePlay() }; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.previous() }; return .success }
    }

    private func updateNowPlaying(force: Bool) {
        if !force, Date().timeIntervalSince(lastNowPlayingUpdate) < 1 { return }
        lastNowPlayingUpdate = Date()
        guard let t = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: listName,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let end = endInfo(for: t).seconds { info[MPMediaItemPropertyPlaybackDuration] = end }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - 保存

    private struct Saved: Codable {
        var tracks: [Track]
        var listName: String
        var overrides: [String: Double]
        var settings: PlayerSettings
        var shuffle: Bool
        var lastID: String?
    }

    private func save() {
        let s = Saved(tracks: tracks, listName: listName, overrides: overrides, settings: settings, shuffle: shuffle, lastID: currentTrack?.id)
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: "state.v1") }
    }

    private func load() {
        if let d = UserDefaults.standard.data(forKey: "state.v1"), let s = try? JSONDecoder().decode(Saved.self, from: d), !s.tracks.isEmpty {
            tracks = s.tracks
            listName = s.listName
            overrides = s.overrides
            settings = s.settings
            shuffle = s.shuffle
            makeOrder()
            if let id = s.lastID, let i = tracks.firstIndex(where: { $0.id == id }), let p = order.firstIndex(of: i) { position = p }
        } else {
            tracks = BundledList.tracks
            listName = BundledList.name
            makeOrder()
        }
    }
}
