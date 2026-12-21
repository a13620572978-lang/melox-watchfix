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
    private var audioSessionActive = false
    private var playRequest = UUID()
    var volume: Float = 1 {
        didSet { player.volume = volume }
    }
    var currentTrack: PreparedTrack? { entries.first?.track }
    var hasCurrentItem: Bool { player.currentItem != nil }
    var isPlaying: Bool { hasCurrentItem && player.timeControlStatus != .paused }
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
    }

    private func observeStatus() {
        statusObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, let item = self.player.currentItem, item.status == .failed else { return }
                self.player.pause()
                self.onFailure?(item.error ?? URLError(.cannotDecodeContentData))
            }
        }
    }

    private func synchronize() {
        guard !entries.isEmpty else { return }
        guard let item = player.currentItem else {
            entries.removeAll()
            statusObservation = nil
            onEnded?()
            return
        }
        guard let count = entries.firstIndex(where: { $0.item === item }), count > 0 else { return }
        entries.removeFirst(count)
        observeStatus()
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

    static func prepare(_ source: WatchPlaybackSource, inBackground: Bool) async throws -> PreparedTrack {
        let url = source.url
        if url.isFileURL {
            return PreparedTrack(url: url, quality: source.quality, isTemporary: false)
        }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("melox-playback-\(UUID().uuidString)")
            .appendingPathExtension(url.pathExtension)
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
            return PreparedTrack(url: destination, quality: source.quality, isTemporary: true)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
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
        player.play()
    }

    func pause() {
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
