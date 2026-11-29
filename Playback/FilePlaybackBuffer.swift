import Foundation

/// File playback trades startup time for a bounded reservoir of completed frames.
/// Capture never uses this policy or its audio/clock gate.
struct FilePlaybackBufferPolicy {
    let targetFPS: Double
    let seconds: Double
    let memoryMB: Int
    let frameBytes: Int

    var capacity: Int {
        let memoryFrames = max(2, memoryMB * 1_048_576 / max(1, frameBytes))
        return min(240, memoryFrames, max(12, Int(ceil(max(1, targetFPS) * (seconds + 0.5)))))
    }
    var readyFrames: Int { max(1, min(capacity - 2, max(4, Int(ceil(max(1, targetFPS) * seconds))))) }

    /// Prepared RGB/features are now shared across engines. Distribute adjacent
    /// pairs immediately instead of serializing four jobs on one model instance.
    static func workerIndex(sequence: Int, workers: Int) -> Int {
        sequence % max(1, workers)
    }
}

struct FilePlaybackBufferState {
    enum Transition { case wait, play, pause, none }
    private(set) var isBuffering = true
    private(set) var rebufferCount = 0

    private var firstSupply: (time: Double, frames: Int)?

    /// Only use the smaller initial reservoir after observing production at
    /// realtime speed. A genuine underrun still waits for the full reservoir.
    mutating func initialThreshold(available: Int, policy: FilePlaybackBufferPolicy,
                                   now: Double) -> Int {
        let full = policy.readyFrames
        guard isBuffering, rebufferCount == 0, available > 0 else { return full }
        guard let firstSupply else {
            firstSupply = (now, available)
            return full
        }
        let elapsed = now - firstSupply.time
        guard elapsed >= 0.3,
              Double(available - firstSupply.frames) >= elapsed * policy.targetFPS else { return full }
        return min(full, max(2, Int(ceil(0.35 * policy.targetFPS))))
    }

    mutating func update(available: Int, readyFrames: Int, drained: Bool,
                         ranOut: Bool) -> Transition {
        if isBuffering {
            if available >= readyFrames || (drained && available > 0) {
                isBuffering = false
                return .play
            }
            return .wait
        }
        if ranOut && !drained {
            isBuffering = true
            rebufferCount += 1
            return .pause
        }
        return .none
    }
}

/// Output clock for file playback at a fixed FPS. Scene detection chooses the
/// pixels for each tick independently of the clock.
struct FilePlaybackFrameGrid {
    private var lastPTS: Double?
    private let epsilon = 1e-7

    func needsTail(at pts: Double) -> Bool {
        lastPTS.map { pts > $0 + epsilon } ?? true
    }

    mutating func visit(from start: Double, through end: Double, targetFPS: Double,
                        emit: (Double, Float) -> Void) {
        guard end > start, targetFPS.isFinite, targetFPS > 0 else { return }
        if end - start > 1 {
            if needsTail(at: start) { emit(start, 0) }
            lastPTS = nil
            return
        }
        var pts = lastPTS ?? start
        if lastPTS == nil { emit(start, 0) }
        let step = 1 / targetFPS
        while pts + step <= end + epsilon {
            pts += step
            let alpha = Float(min(1, max(0, (pts - start) / (end - start))))
            emit(pts, alpha)
        }
        lastPTS = pts
    }
}
