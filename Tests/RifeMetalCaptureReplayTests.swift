import Foundation
import CryptoKit
import CoreVideo
import QuartzCore

/// Replays actual capture inputs without any text detection, ROI or pixel repair.
@main enum RifeMetalCaptureReplayTests {
    static func main() throws {
        guard CommandLine.arguments.count >= 3 else { fatalError("Usage: test INPUT_DIRECTORY OUTPUT_DIRECTORY") }
        let input = URL(fileURLWithPath: CommandLine.arguments[1])
        let output = URL(fileURLWithPath: CommandLine.arguments[2])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: input.appendingPathComponent("source-0.json"))) as! [String: Any]
        let w = metadata["width"] as! Int, h = metadata["height"] as! Int
        let full = metadata["fullRange"] as! Bool
        let matrix = (metadata["colorSpaceCode"] as! NSNumber).int32Value
        func load(_ index: Int) throws -> DecodedVideoFrame {
            let data = try Data(contentsOf: input.appendingPathComponent("source-\(index).nv12"))
            precondition(data.count == w*h*3/2)
            var b: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil,w,h,full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey:[:],kCVPixelBufferMetalCompatibilityKey:true] as CFDictionary,&b) == kCVReturnSuccess)
            let pb=b!;CVPixelBufferLockBaseAddress(pb,[])
            data.withUnsafeBytes { raw in
                for plane in 0..<2 {
                    let rows=plane == 0 ? h:h/2,offset=plane == 0 ? 0:w*h
                    let stride=CVPixelBufferGetBytesPerRowOfPlane(pb,plane),base=CVPixelBufferGetBaseAddressOfPlane(pb,plane)!
                    for row in 0..<rows {memcpy(base+row*stride,raw.baseAddress!+offset+row*w,w)}
                }
            }
            CVPixelBufferUnlockBaseAddress(pb,[])
            return DecodedVideoFrame(pixelBuffer:pb,pts:Double(index)/30,isBT709:matrix != 0,colorSpaceCode:matrix,isFullRange:full)
        }
        func luma(_ pb: CVPixelBuffer) -> [UInt8] {
            CVPixelBufferLockBaseAddress(pb,.readOnly);defer{CVPixelBufferUnlockBaseAddress(pb,.readOnly)}
            let s=CVPixelBufferGetBytesPerRowOfPlane(pb,0),p=CVPixelBufferGetBaseAddressOfPlane(pb,0)!.assumingMemoryBound(to:UInt8.self)
            return (0..<h).flatMap {Array(UnsafeBufferPointer(start:p+$0*s,count:w))}
        }
        let frames=try (0..<16).map(load),sources=frames.map{luma($0.pixelBuffer)}
        if CommandLine.arguments.contains("--held-out") {
            try compareMidpoints(frames: frames, sources: sources, output: output, luma: luma)
            return
        }
        var errors:[Double]=[]
        let compare = CommandLine.arguments.contains("--compare-odf")
        for odf in (compare ? [false,true] : [CommandLine.arguments.contains("--odf")]) {
        for budget in (compare ? [256,384] : odf ? [192,256,384,576] : [192,256,320,384,480,576,720]) {
            let model=RifeMetalFastInterpolator(model: odf ? .odfVFI : .rife425);var error=0.0,count=0,times:[Double]=[]
            for i in frames.indices {
                let start=CACurrentMediaTime()
                guard let result=model.interpolate(frames[i],sourceFPS:30,targetFPS:60,maxInputHeight:budget) else {fatalError(model.snapshot.status)}
                if i>2 {times.append((CACurrentMediaTime()-start)*1000)}
                precondition(result.last!.pixelBuffer === frames[i].pixelBuffer)
                precondition(luma(frames[i].pixelBuffer)==sources[i],"Source pixels must remain unchanged")
                if i==0 {continue}
                precondition(result[0].isInterpolated)
                precondition(CVPixelBufferGetWidth(result[0].pixelBuffer)==w && CVPixelBufferGetHeight(result[0].pixelBuffer)==h)
                let pixels=luma(result[0].pixelBuffer)
                for y in 2..<(h-2) {for x in 2..<(w-2) {
                    let k=y*w+x,a=Int(sources[i-1][k]),b=Int(sources[i][k])
                    guard abs(a-b)<=2 else{continue}
                    let contrast=max(abs(a-Int(sources[i-1][k-2])),abs(a-Int(sources[i-1][k+2])),abs(a-Int(sources[i-1][k-w*2])),abs(a-Int(sources[i-1][k+w*2])))
                    guard contrast>=24 else{continue}
                    error+=abs(Double(pixels[k])-Double(a+b)*0.5);count+=1
                }}
                if i==1 {
                    try Data(pixels).write(to:output.appendingPathComponent("\(odf ? "odf":"fast")-\(budget).gray"))
                    try Data(sources[i]).write(to:output.appendingPathComponent("source.gray"))
                }
            }
            let mae=error/Double(max(1,count));errors.append(mae)
            print(String(format:"%@ full-frame stable-edge MAE %.4f /255 (%d samples), model pair mean %.3fms p95 %.3fms","\(odf ? "odf":"fast")-\(budget)",mae,count,times.reduce(0,+)/Double(times.count),times.sorted()[Int(Double(times.count-1)*0.95)]))
            print(model.snapshot.status)
            precondition(model.snapshot.status.contains("原尺寸合成 \(w)×\(h)"))
        }

        }
        print("PASS: RifeMetal original source identity/pixels and generated full-size output; no text masks")
    }
    /// Even inputs drive interpolation; the seven skipped odd frames provide actual luma targets.
    private static func compareMidpoints(frames: [DecodedVideoFrame], sources: [[UInt8]],
                                         output: URL, luma: (CVPixelBuffer) -> [UInt8]) throws {
        let candidates = [("vt", 384), ("vt", 480), ("vt", 576), ("vt", 720),
                          ("odf", 256), ("odf", 384), ("odf", 480), ("fast", 384)]
        for (name, tier) in candidates {
            let vt = VTOpticalFlowInterpolator()
            let rife = RifeMetalFastInterpolator(model: name == "odf" ? .odfVFI : .rife425)
            var digest = SHA256()
            var error = 0.0, motionError = 0.0
            var count = 0, motionCount = 0
            for i in stride(from: 0, to: frames.count, by: 2) {
                var input = frames[i]
                input.pts = Double(i) / 60
                let result = name == "vt"
                    ? vt.interpolate(input, sourceFPS: 30, targetFPS: 60, maxInferenceHeight: tier)
                    : rife.interpolate(input, sourceFPS: 30, targetFPS: 60, maxInputHeight: tier)
                guard let result else { fatalError(name == "vt" ? vt.snapshot.status : rife.snapshot.status) }
                guard i > 0 else { continue }
                precondition(result.count == 2 && result[0].isInterpolated)
                let pixels = luma(result[0].pixelBuffer)
                let generated = result[0].pixelBuffer
                CVPixelBufferLockBaseAddress(generated, .readOnly)
                for plane in 0..<2 {
                    let stride = CVPixelBufferGetBytesPerRowOfPlane(generated, plane)
                    let base = CVPixelBufferGetBaseAddressOfPlane(generated, plane)!
                    for row in 0..<CVPixelBufferGetHeightOfPlane(generated, plane) {
                        digest.update(bufferPointer: UnsafeRawBufferPointer(start: base + row * stride,
                            count: CVPixelBufferGetWidth(generated)))
                    }
                }
                CVPixelBufferUnlockBaseAddress(generated, .readOnly)
                let truth = sources[i - 1]
                for k in pixels.indices {
                    let diff = abs(Int(pixels[k]) - Int(truth[k]))
                    error += Double(diff)
                    if abs(Int(sources[i - 2][k]) - Int(sources[i][k])) >= 16 {
                        motionError += Double(diff)
                        motionCount += 1
                    }
                }
                count += pixels.count
                if i == 8 {
                    try Data(pixels).write(to: output.appendingPathComponent("\(name)-\(tier).gray"))
                    try Data(truth).write(to: output.appendingPathComponent("truth.gray"))
                }
            }
            print("NV12", name, tier, digest.finalize().map { String(format: "%02x", $0) }.joined())
            let moving = motionCount > 0 ? String(format: "%.4f", motionError / Double(motionCount)) : "n/a"
            print(String(format: "%@ %dp held-out MAE %.4f, moving MAE %@, pixels %d moving %d",
                         name, tier, error / Double(count), moving, count, motionCount))
        }
    }

}
