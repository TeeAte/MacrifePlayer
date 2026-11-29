import Foundation
import CoreVideo
import QuartzCore

/// Recorded 1080p replay. Exercises the independent model instances used by
/// file playback, with round-robin pairs so cross-worker cache misses are visible.
@main enum CoreMLPipelineTests {
    static func main() throws { try run() }

    nonisolated static func run() throws {
        let args = CommandLine.arguments
        let output = URL(fileURLWithPath: args.count > 1 ? args[1] : "/private/tmp/coreml-pipeline")
        let tiers = args.count > 2 ? args[2].split(separator: ",").map(String.init) : ["p256", "p576", "p720"]
        let pairCount = args.count > 3 ? max(30, Int(args[3])!) : 180
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let tenBit = args.dropFirst(4).first == "p010"
        let input = URL(fileURLWithPath: "output/capture-text-live-20261117/player-source")
        let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: input.appendingPathComponent("source-0.json"))) as! [String: Any]
        let width = meta["width"] as! Int, height = meta["height"] as! Int
        let full = meta["fullRange"] as! Bool, matrix = (meta["colorSpaceCode"] as! NSNumber).int32Value
        let format: OSType
        if tenBit {
            format = full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        } else {
            format = full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        let frames = try (0..<16).map { index -> DecodedVideoFrame in
            let data = try Data(contentsOf: input.appendingPathComponent("source-\(index).nv12"))
            precondition(data.count == width * height * 3 / 2)
            var value: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil, width, height, format,
                [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
                &value) == kCVReturnSuccess)
            let pb = value!
            CVPixelBufferLockBaseAddress(pb, [])
            data.withUnsafeBytes { raw in
                for plane in 0..<2 {
                    let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                    let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
                    for row in 0..<(plane == 0 ? height : height / 2) {
                        let src = raw.baseAddress! + (plane == 0 ? 0 : width * height) + row * width
                        let dst = base + row * stride
                        if tenBit {
                            let words = dst.assumingMemoryBound(to: UInt16.self)
                            let bytes = src.assumingMemoryBound(to: UInt8.self)
                            for x in 0..<width { words[x] = (UInt16(bytes[x]) << 8) | (UInt16(x % 4) << 6) }
                        } else {
                            memcpy(dst, src, width)
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            return DecodedVideoFrame(pixelBuffer: pb, pts: Double(index) / 30,
                isBT709: matrix != 0, colorSpaceCode: matrix, isFullRange: full)
        }
        func pixels(_ pb: CVPixelBuffer) -> Data {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            var data = Data()
            for plane in 0..<2 {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
                for row in 0..<(plane == 0 ? height : height / 2) { data.append(base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self), count: width * (tenBit ? 2 : 1)) }
            }
            return data
        }
        let originals = frames.map { pixels($0.pixelBuffer) }
        var reports: [[String: Any]] = []
        for tier in tiers {
            let domain = "CoreMLPipelineTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: domain)!
            defer { defaults.removePersistentDomain(forName: domain) }
            let settings = PlaybackSettings(defaults: defaults)
            settings.rifeRateMode = .x2
            settings.rifeModel = .v426
            settings.interpolationFlowResolution = FlowInferenceResolution(rawValue: tier)!
            let engine = CoreMLRIFEEngine()
            engine.prewarmIfNeeded(settings: settings, sourceWidth: width, sourceHeight: height,
                fullRange: full, colorSpaceCode: matrix, is10Bit: tenBit)
            let deadline = CACurrentMediaTime() + 120
            while !engine.isReady(settings: settings, sourceWidth: width, sourceHeight: height,
                fullRange: full, colorSpaceCode: matrix, is10Bit: tenBit), CACurrentMediaTime() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            precondition(engine.isReady(settings: settings, sourceWidth: width, sourceHeight: height,
                fullRange: full, colorSpaceCode: matrix, is10Bit: tenBit), engine.activeStateText)
            let workers = engine.workerCount
            func pair(_ index: Int, worker: Int) -> [DecodedVideoFrame] {
                let i = index % 15, f0 = frames[i], f1 = frames[i + 1]
                return engine.runPair(workerIndex: worker, f0: f0, f1: f1,
                    ticks: [.init(pts: (f0.pts + f1.pts) / 2, alpha: 0.5, runChain: true)], settings: settings)
            }
            // Warm all five blocks on both model instances before timing.
            for i in 0..<max(4, workers * 2) { _ = autoreleasepool { pair(i, worker: i % workers) } }
            engine.reset()
            let queues = (0..<workers).map { DispatchQueue(label: "benchmark.worker.\($0)") }
            let group = DispatchGroup(), slots = DispatchSemaphore(value: 3), resultLock = NSLock()
            var times: [Double] = [], outputs: [Int: Data] = [:]
            let start = CACurrentMediaTime()
            for index in 0..<pairCount {
                slots.wait(); group.enter()
                queues[index % workers].async {
                    defer { slots.signal(); group.leave() }
                    autoreleasepool {
                        let t = CACurrentMediaTime()
                        let result = pair(index, worker: index % workers)
                        let elapsed = (CACurrentMediaTime() - t) * 1000
                        precondition(result.count == 2 && result[1].isInterpolated, "A real neural midpoint must be produced")
                        precondition(result[0].pts < result[1].pts)
                        precondition(CVPixelBufferGetWidth(result[1].pixelBuffer) == width)
                        precondition(CVPixelBufferGetHeight(result[1].pixelBuffer) == height)
                        let dump = index < 4 ? pixels(result[1].pixelBuffer) : nil
                        resultLock.lock(); times.append(elapsed)
                        if let dump { outputs[index] = dump }
                        resultLock.unlock()
                    }
                }
            }
            group.wait()
            let seconds = CACurrentMediaTime() - start
            for (i, data) in outputs { try data.write(to: output.appendingPathComponent("\(tier)-mid-\(i).nv12")) }
            for i in frames.indices { precondition(pixels(frames[i].pixelBuffer) == originals[i], "Source pixels changed") }
            // Seek/reset must invalidate all prepared state, including shared state.
            engine.reset()
            let resetOutput = pair(0, worker: 0)
            precondition(pixels(resetOutput[1].pixelBuffer) == outputs[0], "Reset must reproduce the same midpoint")
            let f0 = frames[0], f1 = frames[1]
            let mixed = engine.runPair(workerIndex: 1, f0: f0, f1: f1,
                ticks: [0.0, 0.25, 0.5, 0.75, 1.0].map { alpha in
                    .init(pts: f0.pts + Double(alpha) * (f1.pts - f0.pts), alpha: Float(alpha),
                          runChain: alpha > 0 && alpha < 1)
                }, settings: settings, includeSourceFrame: false)
            precondition(mixed.count == 5 && mixed.map(\.isInterpolated) == [false, true, true, true, false])
            precondition(pixels(mixed[2].pixelBuffer) == outputs[0], "Multiple timesteps must reuse the same immutable pair")
            precondition(pixels(mixed[0].pixelBuffer) == pixels(resetOutput[0].pixelBuffer), "Endpoint copy must match source roundtrip")
            for (index, frame) in mixed.enumerated() {
                try pixels(frame.pixelBuffer).write(to: output.appendingPathComponent("\(tier)-grid-\(index).nv12"))
            }
            let report: [String: Any] = ["tier": tier, "pairs": times.count, "seconds": seconds,
                "pairsPerSecond": Double(times.count) / seconds,
                "meanPairMS": times.reduce(0, +) / Double(times.count),
                "p95PairMS": times.sorted()[Int(Double(times.count - 1) * 0.95)], "poolStats": engine.poolStatsText()]
            reports.append(report)
            print(report)
        }
        try JSONSerialization.data(withJSONObject: reports, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("results.json"))
        print("PASS: real multi-worker CoreML inference, original pixels, full-size midpoints, reset determinism")
    }
}
