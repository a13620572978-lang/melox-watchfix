import AVFoundation
import Combine
import Foundation
import MediaPlayer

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

    private var pendingRecovery: Int?
    var isForeground = true {
        didSet {
            guard isForeground != oldValue, isForeground else { return }
            if let ticket = pendingRecovery, ticket == loadGeneration {
                pendingRecovery = nil
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == ticket else { return }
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
    private var upcomingTracks: [Int64: (quality: WatchStreamingQuality, task: TrackPreparation)] = [:]
    private var enqueueTask: Task<Void, Never>?
    private var enqueueGeneration = 0
    private var lastPreloadAttempt = Date.distantPast
    private var lastPublishedPlaybackRate: Float = 0
    private var clockTask: Task<Void, Never>?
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
        if isPlaying || resumeTask != nil {
            pause()
        } else {
            resume()
        }
    }

    private func pause() {
        guard !isLoading else { return }
        resumeTask?.cancel()
        resumeTask = nil
        progress = position(at: Date())
        player.pause()
        isPlaying = false
        refreshNextPreparation()
        persistSession()
        updateNowPlaying()
    }

    private func resume() {
        guard currentSong != nil, !isLoading, !isPlaying, resumeTask == nil else { return }
        if !player.hasCurrentItem {
            let restoredPosition = duration > 0 && progress >= duration ? 0 : progress
            Task {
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
                    self.refreshNextPreparation()
                } catch {
                    guard !Task.isCancelled else { return }
                    self.errorMessage = error.localizedDescription
                }
                self.updateNowPlaying()
            }
        }
    }

    func next() async {
        guard playbackQueue.move(
            by: 1,
            wraps: repeatMode == .all
        ) else { return }
        currentSong = playbackQueue.currentSong
        await loadCurrentSong(autoplay: true)
    }

    func previous() async {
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
        repeatMode = mode
        persistSession()
        refreshNextPreparation()
        updateNowPlaying()
    }

    func toggleShuffle() {
        setShuffleEnabled(!isShuffled)
    }

    func setShuffleEnabled(_ isEnabled: Bool) {
        playbackQueue.setShuffleEnabled(isEnabled)
        persistSession()
        refreshNextPreparation()
        updateNowPlaying()
    }

    func setPlaybackMode(
        isShuffled: Bool,
        repeatMode: WatchRepeatMode
    ) {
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
        guard currentSong != nil else { return }
        let currentPosition = position(at: Date())
        let shouldResume = isPlaying
        await loadCurrentSong(
            autoplay: shouldResume,
            restorePosition: currentPosition
        )
    }

    func setRestoresLastSession(_ isEnabled: Bool) {
        if isEnabled {
            persistSession()
        } else {
            UserDefaults.standard.removeObject(
                forKey: WatchPersistedPlaybackSession.storageKey
            )
        }
    }

    private func loadCurrentSong(
        autoplay: Bool,
        restorePosition: TimeInterval? = nil,
        retryStalledLoad: Bool = true
    ) async {
        guard let currentSong else { return }
        enqueueGeneration += 1
        enqueueTask?.cancel()
        enqueueTask = nil
        player.clearUpcoming()
        loadGeneration += 1
        let generation = loadGeneration
        resumeTask?.cancel()
        resumeTask = nil
        isLoading = true
        // Do not leave a previous track playing behind the newly selected song.
        player.pause()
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
            guard let self, self.loadGeneration == generation, self.isLoading,
                  self.preparation != nil else { return }
            self.preparation?.cancel()
            if retryStalledLoad, self.isForeground {
                self.loadGeneration += 1
                let ticket = self.loadGeneration
                Task { @MainActor in
                    guard self.loadGeneration == ticket else { return }
                    await self.loadCurrentSong(autoplay: autoplay, restorePosition: restorePosition,
                                               retryStalledLoad: false)
                }
            } else {
                self.loadGeneration += 1
                if autoplay && retryStalledLoad { self.pendingRecovery = self.loadGeneration }
                self.preparation = nil
                self.isLoading = false
                self.player.unload()
                self.errorMessage = "加载超时，请点播放重试"
            }
        }
        defer { watchdog.cancel() }
        let queuedPreparation = upcomingTracks.removeValue(forKey: currentSong.id)
        cancelUpcoming()
        preparation?.cancel()
        var didReplaceTrack = false

        do {
            var track: WatchAudioPlaybackEngine.PreparedTrack?
            if let queuedPreparation, queuedPreparation.quality == quality {
                preparation = queuedPreparation.task
                track = try? await queuedPreparation.task.value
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
            errorMessage = error.localizedDescription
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
        Task { [api] in
            try Task.checkCancellation()
            let source = try await api.playbackSource(for: song, quality: quality, inBackground: inBackground)
            try Task.checkCancellation()
            return try await WatchAudioPlaybackEngine.prepare(
                source, expectedDuration: song.duration, inBackground: inBackground
            )
        }
    }

    // Only prepare the immediate successor, in the last third or last 45s.
    private var nearEnd: Bool {
        duration.isFinite && duration > 0 && duration - progress <= min(45, duration / 3)
    }

    private func refreshNextPreparation(keepingQueue: Bool = false) {
        guard !isLoading else { return }
        if !keepingQueue {
            player.clearUpcoming()
            cancelUpcoming()
        }
        guard isPlaying, nearEnd, player.upcomingCount == 0, enqueueTask == nil, upcomingTracks.isEmpty,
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
        lastPreloadAttempt = Date()
        let quality = selectedQuality
        let generation = enqueueGeneration
        let task = prepare(song, quality: quality, inBackground: !isForeground)
        upcomingTracks[song.id] = (quality, task)
        enqueueTask = Task { @MainActor [weak self] in
            let result = await task.result
            guard let self, !Task.isCancelled, self.enqueueGeneration == generation else { return }
            self.enqueueTask = nil
            switch result {
            case .success(let track):
                self.player.enqueue(track, at: 1)
            case .failure:
                self.upcomingTracks.removeValue(forKey: song.id)
                self.lastPreloadAttempt = Date()
            }
        }
    }

    private func cancelUpcoming() {
        enqueueGeneration += 1
        enqueueTask?.cancel()
        enqueueTask = nil
        for transfer in upcomingTracks.values { transfer.task.cancel() }
        upcomingTracks.removeAll()
        lastPreloadAttempt = .distantPast
    }

    private func configureNowPlaying() {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        commands.pauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        commands.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in self?.togglePlayback() }
            return .success
        }
        commands.nextTrackCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in await self?.next() }
            return .success
        }
        commands.previousTrackCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in await self?.previous() }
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
        clockTask?.cancel()
        preparation?.cancel()
        for transfer in upcomingTracks.values { transfer.task.cancel() }
        resumeTask?.cancel()
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
    }

    private func observePlayer() {
        clockTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval: Duration = self?.isForeground == true ? .milliseconds(100) : .milliseconds(500)
                do { try await Task.sleep(for: interval) }
                catch { return }
                guard let self else { return }
                guard !self.isLoading, self.player.hasCurrentItem,
                      self.player.isPlaying || self.isPlaying else { continue }
                self.progress = self.player.currentTime
                let measured = self.player.duration
                if measured > 0, measured != self.duration { self.duration = measured }
                let running = self.player.isPlaying
                if running != self.isPlaying { self.isPlaying = running }
                let now = Date()
                if self.lastPublishedPlaybackRate != self.player.playbackRate ||
                    now.timeIntervalSince(self.lastNowPlayingDate) >= 5 {
                    self.updateNowPlaying()
                }
                if now.timeIntervalSince(self.lastPersistenceDate) >= 30 { self.persistSession() }
                if self.isPlaying, self.nearEnd, self.player.upcomingCount == 0,
                   self.enqueueTask == nil, self.upcomingTracks.isEmpty,
                   now.timeIntervalSince(self.lastPreloadAttempt) >= 12 {
                    self.refreshNextPreparation(keepingQueue: true)
                }
            }
        }
        player.onAdvance = { [weak self] count, track in
            guard let self, !self.isLoading else { return }
            if self.repeatMode != .one {
                for _ in 0..<count {
                    guard self.playbackQueue.move(by: 1, wraps: self.repeatMode == .all) else { return }
                }
            }
            self.cancelUpcoming()
            self.currentSong = self.playbackQueue.currentSong
            self.effectiveStreamingQuality = track.quality
            self.progress = self.player.currentTime
            self.duration = self.player.duration > 0 ? self.player.duration : (self.currentSong?.duration ?? 0)
            self.isPlaying = self.player.isPlaying
            self.updateNowPlaying()
            self.persistSession()
            self.refreshNextPreparation(keepingQueue: true)
        }
        player.onEnded = { [weak self] in
            guard let self, !self.isLoading else { return }
            let generation = self.loadGeneration
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.isPlaying = false
                if self.repeatMode == .one {
                    self.seek(to: 0)
                    self.resume()
                } else if self.canPlayNext {
                    await self.next()
                } else {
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
            self.errorMessage = error.localizedDescription
            self.refreshNextPreparation()
            self.persistSession()
            self.updateNowPlaying()
        }
    }

    private func observeAudioSession() {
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
            wasPlayingBeforeInterruption = isPlaying
            if !isLoading { progress = position(at: Date()) }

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
        guard let data = try? JSONEncoder().encode(session) else { return }
        UserDefaults.standard.set(
            data,
            forKey: WatchPersistedPlaybackSession.storageKey
        )
    }
}

private struct WatchPersistedPlaybackSession: Codable {
    static let storageKey = "melox.watch.playbackSession"

    let queue: [WatchSong]
    let currentIndex: Int
    let progress: TimeInterval
    let repeatMode: String
    let isShuffled: Bool
    let shuffledOrder: [Int]?
}
