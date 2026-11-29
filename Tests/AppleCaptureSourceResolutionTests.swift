import Foundation
import CoreVideo
import QuartzCore

/// Replays actual capture inputs without any text detection, ROI or pixel repair.
@main enum AppleCaptureSourceResolutionTests {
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
        var errors:[Double]=[]
        for native in [false,true] {
            let model=AppleLowLatencyInterpolator();var error=0.0,count=0,times:[Double]=[]
            for i in frames.indices {
                let start=CACurrentMediaTime()
                guard let result=model.interpolate(frames[i],sourceFPS:30,targetFPS:60,maxInferenceHeight:720,
                    restoreSourceSize:true,preserveSourceResolution:native) else {fatalError(model.snapshot.status)}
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
                    try Data(pixels).write(to:output.appendingPathComponent(native ? "native.gray":"scaled720.gray"))
                    try Data(sources[i]).write(to:output.appendingPathComponent("source.gray"))
                }
            }
            let mae=error/Double(max(1,count));errors.append(mae)
            print(String(format:"%@ full-frame stable-edge MAE %.4f /255 (%d samples), model pair mean %.3fms p95 %.3fms",native ? "source-resolution":"scaled720",mae,count,times.reduce(0,+)/Double(times.count),times.sorted()[Int(Double(times.count-1)*0.95)]))
            print(model.snapshot.status)
            if native {precondition(model.snapshot.status.contains("Apple \(w)x\(h)"),"Legacy 720p preference must not downscale native capture")}
        }
        precondition(errors[1]<errors[0]*0.6,"Native capture should substantially reduce resolution-induced edge alternation")
        print("PASS: entire-frame source resolution, original identity/pixels, true generated frames and reduced stable-edge error; no text masks")
    }
}
