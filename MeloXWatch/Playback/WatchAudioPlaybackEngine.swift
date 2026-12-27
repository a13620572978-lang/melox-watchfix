@preconcurrency import AVFoundation
import Foundation

@MainActor
final class WatchAudioPlaybackEngine {
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?
    var onAdvance: ((Int, PreparedTrack) -> Void)?
    private let player = AVQueuePlayer()
    // Keep temporary files alive until AVFoundation has advanced past them.
    private var entries: [(item: AVPlayerItem, track: PreparedTrack)] = []
    private var observation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?
    private var endFailureObserver: NSObjectProtocol?
    private var audioSessionActive = false
    private var wantsPlayback = false
    private var playRequest = UUID()
    var volume: Float = 1 {
        didSet { player.volume = volume }
    }
    var currentTrack: PreparedTrack? { entries.first?.track }
    var hasCurrentItem: Bool { player.currentItem != nil }
    var upcomingCount: Int {
        guard let current = player.currentItem,
              let index = entries.firstIndex(where: { $0.item === current }) else { return 0 }
        return entries.count - index - 1
    }
    var isPlaying: Bool { hasCurrentItem && player.timeControlStatus != .paused }
    var playbackRate: Float { player.rate }
    var currentTime: TimeInterval {
        let value = player.currentTime().seconds
        return value.isFinite ? max(0, value) : 0
    }
    var duration: TimeInterval {
        let value = player.currentItem?.duration.seconds ?? 0
        return value.isFinite ? max(0, value) : 0
    }

    init() {
        player.actionAtItemEnd = .advance
        observation = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.synchronize() }
        }
        endFailureObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let item = notification.object as? AVPlayerItem,
                      self.entries.first?.item === item else { return }
                let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                    ?? item.error ?? URLError(.cannotDecodeContentData)
                self.stopOnFailure(error)
            }
        }
    }

    deinit {
        if let endFailureObserver { NotificationCenter.default.removeObserver(endFailureObserver) }
    }

    private func observeStatus() {
        statusObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, let item = self.player.currentItem, item.status == .failed else { return }
                self.stopOnFailure(item.error ?? URLError(.cannotDecodeContentData))
            }
        }
    }

    private func stopOnFailure(_ error: Error) {
        // A bad item is not a successful end of a song.
        unload()
        onFailure?(error)
    }

    private func synchronize() {
        guard !entries.isEmpty else { return }
        let count = player.currentItem.flatMap { current in
            entries.firstIndex(where: { $0.item === current })
        } ?? entries.count
        if count > 0, let failed = entries.prefix(count).first(where: {
            $0.item.status == .failed || $0.item.error != nil
        }) {
            stopOnFailure(failed.item.error ?? URLError(.cannotDecodeContentData))
            return
        }
        guard player.currentItem != nil else {
            entries.removeAll()
            statusObservation = nil
            onEnded?()
            return
        }
        guard count > 0, count < entries.count else { return }
        entries.removeFirst(count)
        observeStatus()
        // A queue advance must not depend on the SwiftUI scene remaining active.
        if wantsPlayback && player.timeControlStatus == .paused { player.play() }
        onAdvance?(count, entries[0].track)
    }

    func clearUpcoming() {
        guard let first = entries.first, player.currentItem === first.item else { return }
        for entry in entries.dropFirst() { player.remove(entry.item) }
        entries = [first]
    }

    func enqueue(_ track: PreparedTrack, at offset: Int) {
        guard entries.count == offset, let first = entries.first,
              player.currentItem === first.item, let last = entries.last else { return }
        let item = AVPlayerItem(url: track.url)
        guard player.canInsert(item, after: last.item) else { return }
        entries.append((item, track))
        player.insert(item, after: last.item)
    }

    private static let foregroundSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 90
        return URLSession(configuration: configuration)
    }()

    static func prepare(
        _ source: WatchPlaybackSource,
        expectedDuration: TimeInterval,
        inBackground: Bool
    ) async throws -> PreparedTrack {
        let url = source.url
        if url.isFileURL {
            try await validateAudio(at: url, expectedDuration: expectedDuration)
            return PreparedTrack(url: url, quality: source.quality, isTemporary: false)
        }
        let supportedExtensions: Set<String> = ["mp3", "flac", "m4a", "aac", "wav", "aiff", "caf", "mp4"]
        let format = source.format?.lowercased() ?? ""
        let pathExtension = url.pathExtension.lowercased()
        let fileExtension = supportedExtensions.contains(format) ? format :
            (supportedExtensions.contains(pathExtension) ? pathExtension : "")
        var destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("melox-playback-\(UUID().uuidString)")
        if !fileExtension.isEmpty { destination.appendPathExtension(fileExtension) }
        let request = URLRequest(url: url, timeoutInterval: 25)
        do {
            let response: URLResponse
            if inBackground {
                response = try await WatchPlaybackTransfer.shared.download(request, to: destination)
            } else {
                let (temporaryURL, downloadResponse) = try await foregroundSession.download(for: request)
                defer { try? FileManager.default.removeItem(at: temporaryURL) }
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
                response = downloadResponse
            }
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let mime = response.mimeType?.lowercased() ?? ""
            guard !mime.contains("html"), !mime.contains("json"), !mime.hasPrefix("text/") else {
                throw URLError(.cannotDecodeContentData)
            }
            let size = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            // Complete downloads should match the unencoded response body size.
            if response.statusCode == 206 || (response.expectedContentLength > 0 &&
                response.value(forHTTPHeaderField: "Content-Encoding") == nil &&
                Int64(size) != response.expectedContentLength) {
                throw URLError(.cannotDecodeContentData)
            }
            try await validateAudio(at: destination, expectedDuration: expectedDuration)
            try Task.checkCancellation()
            return PreparedTrack(url: destination, quality: source.quality, isTemporary: true)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private static func validateAudio(at url: URL, expectedDuration: TimeInterval) async throws {
        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        let time = try await asset.load(.duration).seconds
        guard playable, time.isFinite, time > 0 else {
            throw URLError(.cannotDecodeContentData)
        }
        // Allow normal metadata/encoder discrepancies, but never quietly queue
        // a substantially shortened preview or corrupted file as a full song.
        if expectedDuration.isFinite, expectedDuration > 0,
           time + max(3, min(12, expectedDuration * 0.08)) < expectedDuration {
            throw WatchNeteaseError.noPlayableSource
        }
    }

    func load(_ track: PreparedTrack, startAt: TimeInterval) throws {
        unload()
        let item = AVPlayerItem(url: track.url)
        entries = [(item, track)]
        player.insert(item, after: nil)
        observeStatus()
        if startAt > 0 { seek(to: startAt) }
    }

    func play() async throws {
        guard hasCurrentItem else { throw PlaybackError.couldNotStart }
        try Task.checkCancellation()
        let request = playRequest
        if !audioSessionActive {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
            try await session.activate()
            try Task.checkCancellation()
            guard request == playRequest else { return }
            audioSessionActive = true
        }
        guard player.currentItem?.status != .failed else { throw PlaybackError.couldNotStart }
        wantsPlayback = true
        player.play()
    }

    func pause() {
        wantsPlayback = false
        playRequest = UUID()
        player.pause()
    }

    func audioSessionWasInterrupted() {
        audioSessionActive = false
        pause()
    }

    func seek(to seconds: TimeInterval) {
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func unload() {
        pause()
        statusObservation = nil
        entries.removeAll()
        player.removeAllItems()
    }

    final class PreparedTrack: Sendable {
        let url: URL
        let quality: WatchStreamingQuality?
        private let isTemporary: Bool

        init(url: URL, quality: WatchStreamingQuality?, isTemporary: Bool) {
            self.url = url
            self.quality = quality
            self.isTemporary = isTemporary
        }

        deinit {
            if isTemporary { try? FileManager.default.removeItem(at: url) }
        }
    }

    private enum PlaybackError: LocalizedError {
        case couldNotStart

        var errorDescription: String? {
            L10n.format(
                "ui.error.playback.enable_failed",
                NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue)
                    .localizedDescription
            )
        }
    }
}
