import AVFoundation
import Combine
import Foundation
import MediaPlayer
import OSLog

@MainActor
final class WatchPlaybackStore: ObservableObject {
    @Published private(set) var currentSong: WatchSong?
    @Published private var playbackQueue = WatchPlaybackQueue()
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var progress: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var repeatMode: WatchRepeatMode = .off
    @Published private(set) var volume: Double = 1
    @Published private(set) var errorMessage: String?
    @Published private(set) var effectiveStreamingQuality:
        WatchStreamingQuality?

    private let logger = Logger(subsystem: "MeloX", category: "Playback")
    private let started = ProcessInfo.processInfo.systemUptime
    private var wantsPlayback = false
    private var routeObserver: NSObjectProtocol?
    private var preloadAttempts = 0
    private let writer = DispatchQueue(label: "MeloX.session", qos: .utility)

    private func trace(_ event: String) {
        let elapsed = Int(ProcessInfo.processInfo.systemUptime - started)
        let depth = player.upcomingCount + (player.hasCurrentItem ? 1 : 0)
        logger.info("+\(elapsed)s index=\(self.currentIndex) active=\(self.isForeground) depth=\(depth) \(event, privacy: .public)")
    }

    private var pendingRecovery: Int?
    var isForeground = true {
        didSet {
            guard isForeground != oldValue else { return }
            trace("scene")
            guard isForeground else { return }
            if wantsPlayback && !isLoading { player.reconcileOnWake() }
            tick()
            if wantsPlayback, let ticket = pendingRecovery, ticket == loadGeneration {
                pendingRecovery = nil
                Task { @MainActor [weak self] in
                    guard let self, self.wantsPlayback, self.loadGeneration == ticket else { return }
                    await self.loadCurrentSong(autoplay: true, restorePosition: self.progress,
                                               retryStalledLoad: false)
                }
                return
            }
            guard isPlaying else { return }
            // Refill the queue promptly on return from suspension without
            // discarding items already queued in AVFoundation.
            refreshNextPreparation(keepingQueue: true)
        }
    }

    private let api: WatchNeteaseAPI
    private let player = WatchAudioPlaybackEngine()
    private typealias TrackPreparation = Task<WatchAudioPlaybackEngine.PreparedTrack, Error>
    private var preparation: TrackPreparation?
    private var upcoming: (id: Int64, quality: WatchStreamingQuality, task: TrackPreparation)?
    private var enqueueTask: Task<Void, Never>?
    private var enqueueGeneration = 0
    private var lastPreloadAttempt = Date.distantPast
    private var lastPublishedPlaybackRate: Float = 0
    private var interruptionObserver: NSObjectProtocol?
    private var resumeTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var lastPersistenceDate = Date.distantPast
    private var lastNowPlayingDate = Date.distantPast
    private var wasPlayingBeforeInterruption = false

    var queue: [WatchSong] {
        playbackQueue.songs
    }

    var currentIndex: Int {
        playbackQueue.currentIndex
    }

    var isShuffled: Bool {
        playbackQueue.isShuffled
    }

    var playbackOrderIndices: [Int] {
        playbackQueue.playbackOrderIndices
    }

    var canPlayNext: Bool {
        playbackQueue.destination(by: 1, wraps: repeatMode == .all) != nil
    }

    init(api: WatchNeteaseAPI) {
        self.api = api
        volume = UserDefaults.standard.double(
            forKey: WatchPreferenceKey.volume
        )
        player.volume = Float(volume)
        restorePersistedSession()
        observePlayer()
        observeAudioSession()
        configureNowPlaying()
    }

    func play(
        _ song: WatchSong,
        in songs: [WatchSong]? = nil
    ) async {
        if let songs, !songs.isEmpty {
            let index =
                songs.firstIndex(where: { $0.id == song.id }) ?? 0
            playbackQueue.replace(with: songs, startingAt: index)
        } else if let index = queue.firstIndex(where: { $0.id == song.id }) {
            playbackQueue.select(index: index)
        } else {
            playbackQueue.replace(with: [song], startingAt: 0)
        }
        currentSong = playbackQueue.currentSong
        await loadCurrentSong(
            autoplay: UserDefaults.standard.bool(
                forKey: WatchPreferenceKey.autoPlaySelection
            )
        )
    }

    func playQueueItem(at index: Int) async {
        guard playbackQueue.select(index: index) else { return }
        currentSong = playbackQueue.currentSong
        await loadCurrentSong(autoplay: true)
    }

    func togglePlayback() {
        if isPlaying || (wantsPlayback && pendingRecovery == nil) || resumeTask != nil {
            pause()
        } else {
            resume()
        }
    }

    private func pause() {
        wantsPlayback = false
        pendingRecovery = nil
        wasPlayingBeforeInterruption = false
        loadGeneration += 1
        resumeTask?.cancel()
        resumeTask = nil
        if isLoading {
            preparation?.cancel()
            preparation = nil
            player.unload()
            isLoading = false
        }
        player.pause()
        player.synchronize()
        progress = position(at: Date())
        isPlaying = false
        trace("pause")
        persistSession()
        updateNowPlaying()
    }

    private func resume() {
        guard currentSong != nil, !isLoading, !isPlaying, resumeTask == nil else { return }
        wantsPlayback = true
        pendingRecovery = nil
        if !player.hasCurrentItem {
            let ticket = loadGeneration
            let restoredPosition = duration > 0 && progress >= duration ? 0 : progress
            Task {
                guard self.wantsPlayback, ticket == self.loadGeneration else { return }
                await loadCurrentSong(
                    autoplay: true,
                    restorePosition: restoredPosition
                )
            }
        } else {
            resumeTask = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                defer {
                    if !Task.isCancelled { self.resumeTask = nil }
                }
                do {
                    if self.progress >= self.duration, self.duration > 0 {
                        self.player.seek(to: 0)
                    }
                    try await self.player.play()
                    guard !Task.isCancelled else { return }
                    self.progress = self.player.currentTime
                    self.isPlaying = self.player.isPlaying
                    self.errorMessage = nil
                    self.refreshNextPreparation(keepingQueue: true)
                } catch {
                    guard !Task.isCancelled else { return }
                    self.wantsPlayback = false
                    self.errorMessage = error.localizedDescription
                }
                self.updateNowPlaying()
            }
        }
    }

    func next() async {
        player.synchronize()
        guard playbackQueue.move(
            by: 1,
            wraps: repeatMode == .all
        ) else { return }
        currentSong = playbackQueue.currentSong
        await loadCurrentSong(autoplay: true)
    }

    func previous() async {
        player.synchronize()
        let behavior = WatchPreviousButtonBehavior(
            rawValue: UserDefaults.standard.string(
                forKey: WatchPreferenceKey.previousButtonBehavior
            ) ?? ""
        ) ?? .restartAfterFiveSeconds
        if behavior == .restartAfterFiveSeconds,
           position(at: Date()) > 5 {
            seek(to: 0)
            return
        }
        guard !queue.isEmpty else { return }
        guard playbackQueue.move(
            by: -1,
            wraps: repeatMode == .all
        ) else {
            return
        }
        currentSong = playbackQueue.currentSong
        await loadCurrentSong(autoplay: true)
    }

    func seek(to seconds: TimeInterval) {
        player.synchronize()
        guard !isLoading else { return }
        let target = max(0, min(seconds, duration))
        player.seek(to: target)
        progress = target
        persistSession()
        updateNowPlaying()
    }

    func cycleRepeatMode() {
        switch repeatMode {
        case .off: setRepeatMode(.all)
        case .all: setRepeatMode(.one)
        case .one: setRepeatMode(.off)
        }
    }

    func setRepeatMode(_ mode: WatchRepeatMode) {
        player.synchronize()
        guard repeatMode != mode else { return }
        repeatMode = mode
        persistSession()
        refreshNextPreparation()
        updateNowPlaying()
    }

    func toggleShuffle() {
        setShuffleEnabled(!isShuffled)
    }

    func setShuffleEnabled(_ isEnabled: Bool) {
        player.synchronize()
        guard isShuffled != isEnabled else { return }
        playbackQueue.setShuffleEnabled(isEnabled)
        persistSession()
        refreshNextPreparation()
        updateNowPlaying()
    }

    func setPlaybackMode(
        isShuffled: Bool,
        repeatMode: WatchRepeatMode
    ) {
        player.synchronize()
        guard self.isShuffled != isShuffled || self.repeatMode != repeatMode else { return }
        playbackQueue.setShuffleEnabled(isShuffled)
        self.repeatMode = repeatMode
        persistSession()
        refreshNextPreparation()
        updateNowPlaying()
    }

    func setVolume(_ value: Double) {
        volume = min(max(value, 0), 1)
        player.volume = Float(volume)
        UserDefaults.standard.set(
            volume,
            forKey: WatchPreferenceKey.volume
        )
    }

    func position(at date: Date) -> TimeInterval {
        !isLoading && player.hasCurrentItem ? player.currentTime : progress
    }

    func reloadForSelectedQuality() async {
        player.synchronize()
        guard currentSong != nil else { return }
        let currentPosition = position(at: Date())
        let shouldResume = wantsPlayback
        await loadCurrentSong(
            autoplay: shouldResume,
            restorePosition: currentPosition
        )
    }

    func setRestoresLastSession(_ isEnabled: Bool) {
        if isEnabled {
            persistSession()
        } else {
            writer.async { UserDefaults.standard.removeObject(forKey: WatchPersistedPlaybackSession.storageKey) }
        }
    }

    private func loadCurrentSong(
        autoplay: Bool,
        restorePosition: TimeInterval? = nil,
        retryStalledLoad: Bool = true,
        reuse: WatchAudioPlaybackEngine.PreparedTrack? = nil
    ) async {
        guard let currentSong else { return }
        pendingRecovery = nil
        wasPlayingBeforeInterruption = false
        wantsPlayback = autoplay
        trace("load")
        enqueueGeneration += 1
        enqueueTask?.cancel()
        enqueueTask = nil
        loadGeneration += 1
        let generation = loadGeneration
        resumeTask?.cancel()
        resumeTask = nil
        isLoading = true
        // Do not leave a previous track playing behind the newly selected song.
        player.unload()
        isPlaying = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        duration = currentSong.duration
        progress = min(max(restorePosition ?? 0, 0), max(duration, 0))
        errorMessage = nil
        effectiveStreamingQuality = nil
        let quality = selectedQuality
        // A deferred background transfer must not hold the player in loading forever.
        let watchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self, self.loadGeneration == generation, self.isLoading else { return }
            self.preparation?.cancel()
            self.preparation = nil
            self.loadGeneration += 1
            self.player.unload()
            self.isLoading = false
            self.trace("timeout")
            if !self.isForeground && autoplay && retryStalledLoad {
                self.pendingRecovery = self.loadGeneration
            } else {
                self.wantsPlayback = false
            }
            self.errorMessage = "加载超时，请点播放重试"
        }
        defer { watchdog.cancel() }
        let queuedPreparation = upcoming
        upcoming = nil
        cancelUpcoming()
        preparation?.cancel()
        var didReplaceTrack = false

        do {
            var track = reuse
            if let queuedPreparation, queuedPreparation.id == currentSong.id, queuedPreparation.quality == quality {
                preparation = queuedPreparation.task
                track = try await queuedPreparation.task.value
            } else {
                queuedPreparation?.task.cancel()
            }
            guard generation == loadGeneration else { return }
            if track == nil {
                let task = prepare(currentSong, quality: quality, inBackground: !isForeground)
                preparation = task
                track = try await task.value
            }
            guard generation == loadGeneration, let track else { return }
            preparation = nil
            try player.load(track, startAt: progress)
            didReplaceTrack = true
            effectiveStreamingQuality = track.quality
            // Publish title/artist before the long-form audio session starts.
            updateNowPlaying(whileLoading: true)
            if autoplay { try await player.play() }
            guard generation == loadGeneration else { return }
            guard player.hasCurrentItem else { throw URLError(.cannotDecodeContentData) }
            if player.duration > 0 { duration = player.duration }
            progress = player.currentTime
            isLoading = false
            isPlaying = player.isPlaying
            persistSession()
        } catch {
            guard generation == loadGeneration else { return }
            preparation = nil
            if !didReplaceTrack { player.unload() }
            isLoading = false
            isPlaying = false
            trace("load failed \(type(of: error)) \((error as NSError).code)")
            if autoplay && retryStalledLoad && !isForeground && Self.transient(error) {
                pendingRecovery = generation
            } else {
                wantsPlayback = false
            }
            errorMessage = Self.message(error)
        }
        refreshNextPreparation()
        updateNowPlaying()
    }

    private var selectedQuality: WatchStreamingQuality {
        WatchStreamingQuality(
            rawValue: UserDefaults.standard.string(forKey: WatchPreferenceKey.streamingQuality) ?? ""
        ) ?? .high
    }

    private func prepare(
        _ song: WatchSong,
        quality: WatchStreamingQuality,
        inBackground: Bool
    ) -> TrackPreparation {
        let start = ProcessInfo.processInfo.systemUptime
        let work = Task { [weak self, api] in
            try Task.checkCancellation()
            let source = try await api.playbackSource(for: song, quality: quality, inBackground: inBackground)
            try Task.checkCancellation()
            let resolved = ProcessInfo.processInfo.systemUptime
            self?.trace("source ms=\(Int((resolved - start) * 1000))")
            let track = try await WatchAudioPlaybackEngine.prepare(
                source, expectedDuration: song.duration, inBackground: inBackground
            )
            let elapsed = ProcessInfo.processInfo.systemUptime - resolved
            self?.trace("download+validate ms=\(Int(elapsed * 1000))")
            return track
        }
        return Task { [weak self] in
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(55)) } catch { return }
                work.cancel()
            }
            defer { deadline.cancel() }
            let result = await withTaskCancellationHandler {
                await work.result
            } onCancel: { work.cancel() }
            try Task.checkCancellation()
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            self?.trace("prepare ms=\(ms) transfer=\(inBackground)")
            if work.isCancelled { throw URLError(.timedOut) }
            return try result.get()
        }
    }

    private static func transient(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(error.code)
    }

    private static func message(_ error: Error) -> String {
        if transient(error) { return "网络不可用或超时，请检查连接后点播放重试" }
        if case WatchNeteaseError.server(let code, _) = error,
           [301, 401, 403, 405, 429, -460].contains(code) {
            return "登录失效或请求受限（\(code)），请在手机重新登录或稍后再试"
        }
        return error.localizedDescription
    }

    private var nearEnd: Bool {
        WatchPreloadPolicy.eligible(duration: duration, position: player.currentTime)
    }

    private func refreshNextPreparation(keepingQueue: Bool = false) {
        guard !isLoading else { return }
        if !keepingQueue {
            player.clearUpcoming()
            cancelUpcoming()
        }
        if player.hasCurrentItem { player.observeThreshold(duration: duration) }
        guard wantsPlayback, isPlaying, nearEnd,
              WatchPreloadPolicy.canStart(attempts: preloadAttempts,
                                          elapsed: Date().timeIntervalSince(lastPreloadAttempt),
                                          queued: player.upcomingCount,
                                          preparing: enqueueTask != nil || upcoming != nil),
              let current = player.currentTrack else { return }
        if repeatMode == .one {
            player.enqueue(current, at: 1)
            return
        }
        guard let index = playbackQueue.destination(by: 1, wraps: repeatMode == .all) else { return }
        let song = queue[index]
        if song.id == currentSong?.id {
            player.enqueue(current, at: 1)
            return
        }
        preloadAttempts += 1
        trace("preload")
        lastPreloadAttempt = Date()
        let quality = selectedQuality
        let generation = enqueueGeneration
        // During active long-form playback use the interactive session. A
        // background transfer may be deferred beyond the entire remaining song.
        let task = prepare(song, quality: quality, inBackground: false)
        upcoming = (song.id, quality, task)
        enqueueTask = Task { @MainActor [weak self] in
            let result = await task.result
            guard let self, !Task.isCancelled, self.enqueueGeneration == generation else { return }
            self.enqueueTask = nil
            switch result {
            case .success(let track):
                guard self.player.currentTrack === current, self.selectedQuality == quality else {
                    self.upcoming = nil
                    return
                }
                self.player.enqueue(track, at: 1)
                self.trace("queued")
            case .failure(let error):
                self.trace("preload failed \(type(of: error)) \((error as NSError).code)")
                if !Self.transient(error) { self.preloadAttempts = 2 }
                self.upcoming = nil
                self.lastPreloadAttempt = Date()
            }
        }
    }

    private func cancelUpcoming() {
        enqueueGeneration += 1
        enqueueTask?.cancel()
        enqueueTask = nil
        upcoming?.task.cancel()
        upcoming = nil
        preloadAttempts = 0
        lastPreloadAttempt = .distantPast
    }

    private func configureNowPlaying() {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in self?.resume() }
            return .success
        }
        commands.pauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in self?.pause() }
            return .success
        }
        commands.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in self?.togglePlayback() }
            return .success
        }
        commands.nextTrackCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in await self?.next() }
            return .success
        }
        commands.previousTrackCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in await self?.previous() }
            return .success
        }
        updateNowPlaying()
    }

    private func updateNowPlaying(whileLoading: Bool = false) {
        guard !isLoading || whileLoading else { return }
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = currentSong != nil && !isPlaying
        commands.pauseCommand.isEnabled = isPlaying
        commands.togglePlayPauseCommand.isEnabled = currentSong != nil
        commands.nextTrackCommand.isEnabled = canPlayNext
        commands.previousTrackCommand.isEnabled = currentSong != nil
        guard player.hasCurrentItem || isPlaying else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = currentSong.map { song in
            var info: [String: Any] = [
                MPNowPlayingInfoPropertyPlaybackQueueIndex: currentIndex,
                MPNowPlayingInfoPropertyPlaybackQueueCount: queue.count,
                MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
                MPMediaItemPropertyTitle: song.name,
                MPMediaItemPropertyArtist: song.artistText,
                MPMediaItemPropertyPlaybackDuration: duration,
                MPNowPlayingInfoPropertyElapsedPlaybackTime: player.hasCurrentItem ? player.currentTime : progress,
                MPNowPlayingInfoPropertyPlaybackRate: Double(player.playbackRate),
                MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
                MPNowPlayingInfoPropertyExternalContentIdentifier: String(song.id),
                MPNowPlayingInfoPropertyIsLiveStream: false,
            ]
            if let album = song.album { info[MPMediaItemPropertyAlbumTitle] = album.name }
            return info
        }
        lastPublishedPlaybackRate = player.playbackRate
        lastNowPlayingDate = Date()
    }

    deinit {
        enqueueTask?.cancel()
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        preparation?.cancel()
        upcoming?.task.cancel()
        resumeTask?.cancel()
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
    }

    private func tick() {
        guard !isLoading else { return }
        player.synchronize()
        guard player.hasCurrentItem, wantsPlayback else { return }
        let time = player.currentTime
        if abs(progress - time) >= (isForeground ? 0.45 : 5) { progress = time }
        let measured = player.duration
        if measured > 0, measured != duration { duration = measured }
        if player.isPlaying && !isPlaying { isPlaying = true }
        let now = Date()
        if lastPublishedPlaybackRate != player.playbackRate ||
            now.timeIntervalSince(lastNowPlayingDate) >= (isForeground ? 10 : 30) {
            updateNowPlaying()
        }
        if now.timeIntervalSince(lastPersistenceDate) >= 60 { persistSession() }
        refreshNextPreparation(keepingQueue: true)
    }

    private func observePlayer() {
        player.onTime = { [weak self] in self?.tick() }
        player.onAdvance = { [weak self] count, track in
            guard let self, !self.isLoading else { return }
            if self.repeatMode != .one {
                for _ in 0..<count {
                    guard self.playbackQueue.move(by: 1, wraps: self.repeatMode == .all) else { return }
                }
            }
            self.cancelUpcoming()
            self.trace("advance")
            self.currentSong = self.playbackQueue.currentSong
            self.effectiveStreamingQuality = track.quality
            self.progress = self.player.currentTime
            self.duration = self.player.duration > 0 ? self.player.duration : (self.currentSong?.duration ?? 0)
            self.isPlaying = self.player.isPlaying
            self.updateNowPlaying()
            self.persistSession()
            self.refreshNextPreparation(keepingQueue: true)
        }
        player.onEnded = { [weak self] last in
            guard let self, !self.isLoading, self.wantsPlayback else { return }
            self.trace("drained")
            let generation = self.loadGeneration
            Task { @MainActor [weak self] in
                guard let self, self.wantsPlayback, self.loadGeneration == generation else { return }
                self.isPlaying = false
                if self.repeatMode == .one {
                    await self.loadCurrentSong(autoplay: true, reuse: last)
                } else if self.playbackQueue.move(by: 1, wraps: self.repeatMode == .all) {
                    let same = self.currentSong?.id == self.playbackQueue.currentSong?.id
                    self.currentSong = self.playbackQueue.currentSong
                    await self.loadCurrentSong(autoplay: true, reuse: same ? last : nil)
                } else {
                    self.wantsPlayback = false
                    self.player.seek(to: self.duration)
                    self.progress = self.duration
                    self.persistSession()
                    self.updateNowPlaying()
                }
            }
        }
        player.onFailure = { [weak self] error in
            guard let self, !self.isLoading else { return }
            self.isPlaying = false
            self.wantsPlayback = false
            self.errorMessage = Self.message(error)
            self.refreshNextPreparation()
            self.persistSession()
            self.updateNowPlaying()
        }
    }

    private func observeAudioSession() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            MainActor.assumeIsolated {
                self?.pause()
                self?.player.audioSessionWasInterrupted()
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { notification in
            let rawType = notification.userInfo?[
                AVAudioSessionInterruptionTypeKey
            ] as? UInt
            let rawOptions = notification.userInfo?[
                AVAudioSessionInterruptionOptionKey
            ] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let rawType else { return }
                self?.handleAudioInterruption(
                    rawType: rawType,
                    rawOptions: rawOptions
                )
            }
        }
    }

    private func handleAudioInterruption(
        rawType: UInt,
        rawOptions: UInt
    ) {
        guard let type = AVAudioSession.InterruptionType(
            rawValue: rawType
        ) else {
            return
        }

        switch type {
        case .began:
            let restore = wantsPlayback
            pause()
            wasPlayingBeforeInterruption = restore

            player.audioSessionWasInterrupted()
            isPlaying = false
            updateNowPlaying()
        case .ended:
            let shouldResume = AVAudioSession.InterruptionOptions(
                rawValue: rawOptions
            )
            .contains(.shouldResume)
            if wasPlayingBeforeInterruption,
               shouldResume,
               UserDefaults.standard.bool(
                forKey: WatchPreferenceKey.resumesAfterInterruption
               ) {
                resume()
            }
            wasPlayingBeforeInterruption = false
        @unknown default:
            break
        }
    }

    private func restorePersistedSession() {
        guard UserDefaults.standard.bool(
            forKey: WatchPreferenceKey.restoresLastSession
        ),
        let data = UserDefaults.standard.data(
            forKey: WatchPersistedPlaybackSession.storageKey
        ),
        let session = try? JSONDecoder().decode(
            WatchPersistedPlaybackSession.self,
            from: data
        ),
        !session.queue.isEmpty else {
            return
        }

        playbackQueue.restore(
            songs: session.queue,
            currentIndex: session.currentIndex,
            isShuffled: session.isShuffled,
            shuffledOrder: session.shuffledOrder ?? []
        )
        currentSong = playbackQueue.currentSong
        duration = currentSong?.duration ?? 0
        progress = min(max(session.progress, 0), duration)

        repeatMode =
            WatchRepeatMode(rawValue: session.repeatMode) ?? .off
    }

    private func persistSession() {
        lastPersistenceDate = Date()
        guard UserDefaults.standard.bool(
            forKey: WatchPreferenceKey.restoresLastSession
        ),
        !queue.isEmpty else {
            return
        }
        let session = WatchPersistedPlaybackSession(
            queue: queue,
            currentIndex: currentIndex,
            progress: position(at: Date()),
            repeatMode: repeatMode.rawValue,
            isShuffled: isShuffled,
            shuffledOrder: playbackQueue.shuffledOrder
        )
        writer.async {
            guard let data = try? JSONEncoder().encode(session) else { return }
            UserDefaults.standard.set(data, forKey: WatchPersistedPlaybackSession.storageKey)
        }
    }
}

nonisolated private struct WatchPersistedPlaybackSession: Codable {
    static let storageKey = "melox.watch.playbackSession"

    let queue: [WatchSong]
    let currentIndex: Int
    let progress: TimeInterval
    let repeatMode: String
    let isShuffled: Bool
    let shuffledOrder: [Int]?
}
