import Foundation

struct WatchPlaybackQueue {
    private(set) var songs: [WatchSong] = []
    private(set) var currentIndex = 0
    private(set) var isShuffled = false

    private(set) var shuffledOrder: [Int] = []
    private var shuffledPosition = 0

    var currentSong: WatchSong? {
        guard songs.indices.contains(currentIndex) else { return nil }
        return songs[currentIndex]
    }

    var playbackOrderIndices: [Int] {
        guard isShuffled else {
            return Array(songs.indices)
        }
        return shuffledOrder
    }

    mutating func replace(
        with songs: [WatchSong],
        startingAt index: Int
    ) {
        self.songs = songs
        currentIndex = songs.isEmpty
            ? 0
            : min(max(index, 0), songs.count - 1)
        if isShuffled {
            rebuildShuffleOrder()
        }
    }

    @discardableResult
    mutating func select(index: Int) -> Bool {
        guard songs.indices.contains(index) else { return false }
        currentIndex = index
        alignShufflePosition()
        return true
    }

    @discardableResult
    mutating func move(by offset: Int, wraps: Bool) -> Bool {
        guard let index = destination(by: offset, wraps: wraps) else { return false }
        return select(index: index)
    }

    func destination(by offset: Int, wraps: Bool) -> Int? {
        guard !songs.isEmpty else { return nil }

        let position = isShuffled
            ? shuffledPosition
            : currentIndex
        var destination = position + offset
        if !songs.indices.contains(destination) {
            guard wraps else { return nil }
            destination = (destination % songs.count + songs.count) % songs.count
        }

        return isShuffled ? shuffledOrder[destination] : destination
    }

    mutating func setShuffleEnabled(_ isEnabled: Bool) {
        guard isShuffled != isEnabled else { return }
        isShuffled = isEnabled
        if isEnabled {
            rebuildShuffleOrder()
        } else {
            shuffledOrder = []
            shuffledPosition = 0
        }
    }

    mutating func restore(
        songs: [WatchSong],
        currentIndex: Int,
        isShuffled: Bool,
        shuffledOrder: [Int]
    ) {
        self.songs = songs
        self.currentIndex = songs.isEmpty
            ? 0
            : min(max(currentIndex, 0), songs.count - 1)
        self.isShuffled = isShuffled

        if isShuffled, isValidShuffleOrder(shuffledOrder) {
            self.shuffledOrder = shuffledOrder
            shuffledPosition =
                shuffledOrder.firstIndex(of: self.currentIndex) ?? 0
        } else if isShuffled {
            rebuildShuffleOrder()
        } else {
            self.shuffledOrder = []
            shuffledPosition = 0
        }
    }

    private mutating func rebuildShuffleOrder() {
        guard songs.indices.contains(currentIndex) else {
            shuffledOrder = []
            shuffledPosition = 0
            return
        }
        shuffledOrder = [currentIndex]
            + songs.indices
            .filter { $0 != currentIndex }
            .shuffled()
        shuffledPosition = 0
    }

    private mutating func alignShufflePosition() {
        guard isShuffled else { return }
        if let position = shuffledOrder.firstIndex(of: currentIndex) {
            shuffledPosition = position
        } else {
            rebuildShuffleOrder()
        }
    }

    private func isValidShuffleOrder(_ order: [Int]) -> Bool {
        order.count == songs.count
            && Set(order) == Set(songs.indices)
    }
}

enum WatchPreloadPolicy {
    static func canStart(attempts: Int, elapsed: Double, queued: Int, preparing: Bool) -> Bool {
        !preparing && queued == 0 && attempts < 2 && (attempts == 0 || elapsed >= 12)
    }

    static func threshold(_ duration: TimeInterval) -> TimeInterval? {
        guard duration.isFinite, duration > 0 else { return nil }
        return duration - min(45, duration / 3)
    }

    static func eligible(duration: TimeInterval, position: TimeInterval) -> Bool {
        guard let start = threshold(duration) else { return false }
        return position.isFinite && position >= start && position < duration
    }
}
