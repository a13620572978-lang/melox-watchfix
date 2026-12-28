import Foundation

@MainActor
final class WatchPlaybackTransfer: NSObject, URLSessionDownloadDelegate, URLSessionDataDelegate {
    static let shared = WatchPlaybackTransfer()
    static let identifier = "\(Bundle.main.bundleIdentifier ?? "moye.MeloX.watchkitapp").playback-transfers"

    private enum Operation {
        case download(destination: URL)
        case upload
    }

    private struct Transfer {
        let operation: Operation
        let continuation: CheckedContinuation<(Data, URLResponse), Error>
        var body = Data()
        var downloadResult: Result<Void, Error>?
    }

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.timeoutIntervalForResource = 55
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }()
    private var transfers: [Int: Transfer] = [:]
    private var backgroundWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var finishedBackgroundEvents = false

    func download(_ request: URLRequest, to destination: URL) async throws -> URLResponse {
        let (_, response) = try await run(session.downloadTask(with: request), as: .download(destination: destination))
        return response
    }

    func post(_ request: URLRequest, body: Data) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let bodyFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try body.write(to: bodyFile, options: .atomic)
        defer { try? FileManager.default.removeItem(at: bodyFile) }
        let task = session.uploadTask(with: request, fromFile: bodyFile)
        return try await run(task, as: .upload)
    }

    private func run(_ task: URLSessionTask, as operation: Operation) async throws -> (Data, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                transfers[task.taskIdentifier] = Transfer(operation: operation, continuation: continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
            Task { @MainActor in self.complete(task, error: CancellationError()) }
        }
    }

    func handleBackgroundEvents() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if finishedBackgroundEvents || Task.isCancelled {
                    finishedBackgroundEvents = false
                    continuation.resume()
                } else {
                    backgroundWaiters[id] = continuation
                    _ = session
                }
            }
        } onCancel: {
            Task { @MainActor in self.backgroundWaiters.removeValue(forKey: id)?.resume() }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // URLSession serializes these callbacks on the main operation queue.
        // The temporary download must be moved before this callback returns.
        MainActor.assumeIsolated {
            let id = downloadTask.taskIdentifier
            guard case .download(let destination)? = transfers[id]?.operation else { return }
            transfers[id]?.downloadResult = Result {
                try FileManager.default.moveItem(at: location, to: destination)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated { () -> Void in
            transfers[dataTask.taskIdentifier]?.body.append(data)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated { complete(task, error: error) }
    }

    private func complete(_ task: URLSessionTask, error: Error?) {
        guard let transfer = transfers.removeValue(forKey: task.taskIdentifier) else { return }
        do {
            if let error { throw error }
            guard let response = task.response else { throw URLError(.badServerResponse) }
            if case .download = transfer.operation {
                guard let result = transfer.downloadResult else { throw URLError(.cannotCreateFile) }
                try result.get()
            }
            transfer.continuation.resume(returning: (transfer.body, response))
        } catch {
            if case .download(let destination) = transfer.operation {
                try? FileManager.default.removeItem(at: destination)
            }
            transfer.continuation.resume(throwing: error)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            finishedBackgroundEvents = backgroundWaiters.isEmpty
            let waiters = backgroundWaiters.values
            backgroundWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }
}
