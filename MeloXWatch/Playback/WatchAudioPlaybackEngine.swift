@preconcurrency import AVFoundation
import Foundation

@MainActor
final class WatchAudioPlaybackEngine: NSObject, AVAudioPlayerDelegate {
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?
    private var player: AVAudioPlayer?
    private var track: PreparedTrack?
    private var audioSessionActive = false
    private var playRequest = UUID()
    var volume: Float = 1 {
        didSet { player?.volume = volume }
    }
    var hasCurrentItem: Bool { player != nil }
    var isPlaying: Bool { player?.isPlaying == true }
    var currentTime: TimeInterval { player?.currentTime ?? 0 }
    var duration: TimeInterval { player?.duration ?? 0 }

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
        let player = try AVAudioPlayer(contentsOf: track.url)
        unload()
        self.player = player
        self.track = track
        player.delegate = self
        player.volume = volume
        seek(to: startAt)
    }

    func play() async throws {
        guard let player else { return }
        try Task.checkCancellation()
        if audioSessionActive, player.play() { return }

        // The previous track may have ended while the app was still in the background.
        audioSessionActive = false
        let request = playRequest
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
        try await session.activate()
        try Task.checkCancellation()
        guard request == playRequest else { return }
        guard player.play() else {
            throw PlaybackError.couldNotStart
        }
        audioSessionActive = true
    }

    func pause() {
        playRequest = UUID()
        player?.pause()
    }

    func audioSessionWasInterrupted() {
        audioSessionActive = false
        pause()
    }

    func seek(to seconds: TimeInterval) {
        if let player { player.currentTime = min(max(seconds, 0), player.duration) }
    }
    func unload() {
        playRequest = UUID()
        player?.stop()
        player?.delegate = nil
        player = nil
        track = nil
    }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard player === self.player else { return }
        if flag { onEnded?() }
        else { onFailure?(URLError(.cannotDecodeContentData)) }
    }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        guard player === self.player, let error else { return }
        onFailure?(error)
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
