import Foundation

@main
enum FilePlaybackBufferTests {
    static func main() {
        var state = FilePlaybackBufferState()
        precondition(state.update(available: 7, readyFrames: 8, drained: false, ranOut: false) == .wait)
        precondition(state.isBuffering)
        precondition(state.update(available: 8, readyFrames: 8, drained: false, ranOut: false) == .play)
        precondition(state.update(available: 0, readyFrames: 8, drained: false, ranOut: false) == .none,
                     "A not-yet-due frame interval is not an underrun")
        precondition(state.update(available: 0, readyFrames: 8, drained: false, ranOut: true) == .pause)
        precondition(state.isBuffering && state.rebufferCount == 1)
        precondition(state.update(available: 1, readyFrames: 8, drained: false, ranOut: false) == .wait,
                     "Do not repeatedly restart audio for every late AI pair")
        precondition(state.update(available: 8, readyFrames: 8, drained: false, ranOut: false) == .play)
        precondition(state.update(available: 0, readyFrames: 8, drained: true, ranOut: true) == .none)
        state = FilePlaybackBufferState()
        precondition(state.update(available: 3, readyFrames: 60, drained: true, ranOut: false) == .play,
                     "Short videos and tails must not wait for an unreachable buffer threshold")

        var grid = FilePlaybackFrameGrid()
        var times: [Double] = []
        for index in 0..<288 {
            grid.visit(from: Double(index)/24, through: Double(index + 1)/24, targetFPS: 60) { pts, alpha in
                precondition((0...1).contains(alpha))
                times.append(pts)
            }
        }
        precondition(times.count == 721 && !grid.needsTail(at: 12))
        precondition(times.enumerated().allSatisfy { abs($0.element - Double($0.offset)/60) < 1e-7 })
        grid.visit(from: 12, through: 15, targetFPS: 60) { _,_ in preconditionFailure("Gap replayed") }
        precondition(grid.needsTail(at: 15))
        var resumed: [Double] = []
        grid.visit(from: 15, through: 15.001, targetFPS: 60) { pts,_ in resumed.append(pts) }
        grid.visit(from: 15.001, through: 15.002, targetFPS: 60) { pts,_ in resumed.append(pts) }
        precondition(resumed == [15] && grid.needsTail(at: 15.002))

        let fourK = FilePlaybackBufferPolicy(targetFPS: 48, seconds: 2, memoryMB: 1024,
                                            frameBytes: 4096 * 2304 * 2)
        precondition(fourK.capacity * fourK.frameBytes <= 1024 * 1_048_576)
        precondition(fourK.readyFrames < fourK.capacity)
        let hd = FilePlaybackBufferPolicy(targetFPS: 48, seconds: 2, memoryMB: 1024,
                                         frameBytes: 1920 * 1080 * 2)
        precondition(hd.readyFrames == 96 && hd.capacity > hd.readyFrames)
        var fastStart = FilePlaybackBufferState()
        precondition(fastStart.initialThreshold(available: 2, policy: hd, now: 0) == hd.readyFrames)
        precondition(fastStart.initialThreshold(available: 4, policy: hd, now: 0.32) == hd.readyFrames)
        let reduced = fastStart.initialThreshold(available: 23, policy: hd, now: 0.4)
        precondition(reduced == 17)
        precondition(fastStart.update(available: 23, readyFrames: reduced, drained: false, ranOut: false) == .play)
        precondition(fastStart.update(available: 0, readyFrames: reduced, drained: false, ranOut: true) == .pause)
        precondition(fastStart.initialThreshold(available: 24, policy: hd, now: 0.42) == hd.readyFrames)

        let pcm = PCMChunk(planes: [[1, 2, 3, 4], [5, 6, 7, 8]], pts: 2, sampleRate: 4)
        precondition(pcm.starting(at: 1)?.planes == pcm.planes)
        precondition(pcm.starting(at: 2.26)?.planes == [[3, 4], [7, 8]])
        precondition(pcm.starting(at: 2.26)?.pts == 2.5)
        precondition(pcm.starting(at: 3) == nil)
        let eightK = FilePlaybackBufferPolicy(targetFPS: 60, seconds: 2, memoryMB: 256,
                                             frameBytes: 7680 * 4320 * 3)
        precondition(eightK.capacity * eightK.frameBytes <= 256 * 1_048_576)
        precondition(eightK.readyFrames > 0 && eightK.readyFrames < eightK.capacity)
        precondition((0..<8).map { FilePlaybackBufferPolicy.workerIndex(sequence: $0, workers: 2) }
            == [0,1,0,1,0,1,0,1])
        precondition((0..<6).map { FilePlaybackBufferPolicy.workerIndex(sequence: $0, workers: 3) }
            == [0,1,2,0,1,2])

        let queue = BoundedQueue<Int>(capacity: 6)
        precondition(queue.push(1, limit: 2) && queue.push(2, limit: 2))
        precondition(!queue.push(3, timeout: 0.01, limit: 2), "File backpressure must retain old frames")
        precondition(queue.tryPop() == 1 && queue.push(3, limit: 2))
        precondition(queue.tryPop() == 2 && queue.tryPop() == 3)
        print("PASS: file startup/rebuffer/EOF gate, 4K memory budget, balanced workers and lossless queue backpressure")
    }
}
