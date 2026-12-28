// Compile alongside the actual queue without importing watch-only UI models.
import Foundation
struct WatchSong { let id: Int }
for (duration, start) in [(240.0, 195.0), (60, 40), (135, 90), (3, 2)] {
    precondition(!WatchPreloadPolicy.eligible(duration: duration, position: start - 0.01))
    precondition(WatchPreloadPolicy.eligible(duration: duration, position: start))
    precondition(!WatchPreloadPolicy.eligible(duration: duration, position: duration))
}
for invalid in [0, -1, Double.infinity, Double.nan] {
    precondition(WatchPreloadPolicy.threshold(invalid) == nil)
}
var queue = WatchPlaybackQueue()
precondition(queue.destination(by: 1, wraps: true) == nil)
let songs = (0..<8).map { WatchSong(id: $0) }
queue.replace(with: songs, startingAt: 0)
for i in 1..<8 {
    precondition(queue.destination(by: 1, wraps: false) == i)
    precondition(queue.currentIndex == i - 1)
    precondition(queue.move(by: 1, wraps: false))
}
precondition(!queue.move(by: 1, wraps: false))
precondition(queue.move(by: 1, wraps: true) && queue.currentIndex == 0)
precondition(queue.move(by: -1, wraps: true) && queue.currentIndex == 7)
let order = [3, 1, 7, 0, 5, 4, 2, 6]
queue.restore(songs: songs, currentIndex: 3, isShuffled: true, shuffledOrder: order)
for index in order.dropFirst() {
    precondition(queue.move(by: 1, wraps: false) && queue.currentIndex == index)
}
precondition(queue.destination(by: 1, wraps: true) == 3)
queue.restore(songs: songs, currentIndex: 4, isShuffled: true, shuffledOrder: Array(repeating: 0, count: 8))
precondition(queue.playbackOrderIndices.first == 4 && Set(queue.playbackOrderIndices) == Set(0..<8))
queue.replace(with: [songs[0]], startingAt: 99)
precondition(queue.destination(by: 1, wraps: true) == 0)
precondition(queue.destination(by: 1, wraps: false) == nil)
print("PASS: thresholds, eight tracks, wrap, shuffle, invalid restore, singleton")

let now = Date(timeIntervalSinceReferenceDate: 1000)
let account = MeloXWatchAccountSnapshot(cookie: "fixture", nickname: "Test",
                                        avatarURLString: nil, updatedAt: now, userID: 1)
let signedIn = MeloXWatchSnapshot(account: account, updatedAt: now)
let logout = MeloXWatchSnapshot(account: .empty, updatedAt: now.addingTimeInterval(1))
for snapshot in [signedIn, logout] {
    let message = MeloXWatchEnvelope.message(snapshot: snapshot)
    precondition(MeloXWatchEnvelope.decode(message)?.snapshot == snapshot)
}
precondition(!signedIn.accepts(after: logout.updatedAt, current: .distantPast))
precondition(!signedIn.accepts(after: .distantPast, current: logout.updatedAt))
precondition(logout.accepts(after: now, current: now))
precondition(MeloXWatchEnvelope.decode(MeloXWatchEnvelope.snapshotRequestMessage)?.kind == .requestSnapshot)
print("PASS: account snapshot, logout, stale delivery, request")

precondition(WatchPreloadPolicy.canStart(attempts: 0, elapsed: 0, queued: 0, preparing: false))
precondition(!WatchPreloadPolicy.canStart(attempts: 0, elapsed: 99, queued: 1, preparing: false))
precondition(!WatchPreloadPolicy.canStart(attempts: 0, elapsed: 99, queued: 0, preparing: true))
precondition(!WatchPreloadPolicy.canStart(attempts: 1, elapsed: 11.9, queued: 0, preparing: false))
precondition(WatchPreloadPolicy.canStart(attempts: 1, elapsed: 12, queued: 0, preparing: false))
precondition(!WatchPreloadPolicy.canStart(attempts: 2, elapsed: 99, queued: 0, preparing: false))
print("PASS: one pending or queued item, retry interval and cap")
