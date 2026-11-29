import Foundation
import CoreVideo
import QuartzCore
import RifeMetalCore

@main
enum ODFInterpolationTests {
    static func makeSource() -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil,1920,1080,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey:[:],kCVPixelBufferMetalCompatibilityKey:true] as CFDictionary,&buffer)==kCVReturnSuccess)
        let b=buffer!;CVPixelBufferLockBaseAddress(b,[])
        let p=CVPixelBufferGetBaseAddressOfPlane(b,0)!.assumingMemoryBound(to:UInt8.self),stride=CVPixelBufferGetBytesPerRowOfPlane(b,0)
        for y in 0..<1080 { for x in 0..<1920 { p[y*stride+x]=UInt8(90+((x/3+y/3)%2)*80+x/120) } }
        memset(CVPixelBufferGetBaseAddressOfPlane(b,1)!,128,CVPixelBufferGetBytesPerRowOfPlane(b,1)*540)
        CVPixelBufferUnlockBaseAddress(b,[]);return b
    }
    static func pixels(_ b: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(b,.readOnly);defer { CVPixelBufferUnlockBaseAddress(b,.readOnly) }
        let p=CVPixelBufferGetBaseAddressOfPlane(b,0)!.assumingMemoryBound(to:UInt8.self),stride=CVPixelBufferGetBytesPerRowOfPlane(b,0)
        return (0..<1080).flatMap { Array(UnsafeBufferPointer(start:p+$0*stride,count:1920)) }
    }
    static func main() throws {
        let resources = Bundle.main.resourceURL!
        let bundle = Bundle(url: resources.appendingPathComponent("RifeMetal_RifeMetal.bundle"))!
        let url = bundle.url(forResource: "odf-vfi-fourstage",withExtension:"rmw")!
        let weights = try WeightStore(url:url)
        precondition(weights.header.model == "odf-ifnet425-fourstage-acc-v1")
        precondition(weights.header.scaleList == [16,8,4,2])
        precondition(weights.header.ifblockChannels == [192,128,96,64])
        precondition(weights.header.tensors.count == 128 && !weights.header.tensors.contains{$0.name.hasPrefix("block4.")})
        let original = try WeightStore(url:bundle.url(forResource:"rife-v4.25",withExtension:"rmw")!)
        precondition(original.header.scaleList.count == 5)
        var bytes = try Data(contentsOf:url)
        let length=bytes.withUnsafeBytes{Int($0.loadUnaligned(fromByteOffset:8,as:UInt32.self).littleEndian)}
        var header=try JSONSerialization.jsonObject(with:bytes.subdata(in:12..<(12+length))) as! [String:Any]
        header["scale_list"]=[16,8,4,1]
        let encoded=try JSONSerialization.data(withJSONObject:header,options:.sortedKeys)
        let payload=bytes.suffix(from:((12+length+15)/16)*16)
        bytes=Data([0x52,0x4d,0x57,0x31,2,0,0,0]);var size=UInt32(encoded.count).littleEndian
        withUnsafeBytes(of:&size){bytes.append(contentsOf:$0)}
        bytes.append(encoded);while bytes.count%16 != 0{bytes.append(0)};bytes.append(payload)
        let temporary=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".rmw")
        try bytes.write(to:temporary);defer{try? FileManager.default.removeItem(at:temporary)}
        do {_ = try WeightStore(url:temporary);fatalError("Noncanonical ODF stage scales must be rejected")} catch is WeightStoreError {}
        print("PASS: official four-stage contract, legacy five-stage loading and malformed four-stage rejection")
        let engine=RifeMetalFastInterpolator(model: .odfVFI)
        for index in 0..<4 {
            let source=makeSource()
            let frame=DecodedVideoFrame(pixelBuffer:source,pts:Double(index)/60)
            let start=CACurrentMediaTime()
            guard let output=engine.interpolate(frame,sourceFPS:60,targetFPS:120,maxInputHeight:256) else {
                fatalError(engine.snapshot.status)
            }
            precondition(output.last!.pixelBuffer===source)
            guard index>0 else { continue }
            precondition(output.count==2 && output[0].isInterpolated)
            let truth=pixels(source)
            let generated=pixels(output[0].pixelBuffer)
            var error=0.0
            for y in 350..<730 { for x in 650..<1270 { let i=y*1920+x; error+=abs(Double(truth[i])-Double(generated[i])) } }
            let mae=error/(380*620)
            print(String(format:"ODF-VFI 256 budget / 1080p source: static fine-detail MAE %.3f, pair %.2fms",mae,(CACurrentMediaTime()-start)*1000))
            fflush(stdout)
            precondition(mae<16,"Original-resolution warp must retain source texture instead of returning a low-resolution enlargement")
        }
        precondition(engine.snapshot.frames==3)
        precondition(engine.snapshot.status.contains("原尺寸合成 1920×1080"))
        precondition(engine.snapshot.status.contains("光流 512×256"))
        precondition(engine.snapshot.status.contains("ODF-VFI"))
        print(engine.snapshot.status)
        engine.discardPreviousFrame()
        for index in 0..<2 {
            let source = makeSource()
            CVPixelBufferLockBaseAddress(source, [])
            let stride = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
            let y = CVPixelBufferGetBaseAddressOfPlane(source, 0)!.assumingMemoryBound(to: UInt8.self)
            memset(y, 64, stride * 1080)
            for row in 400..<600 { for x in (400+index*24)..<(600+index*24) { y[row*stride+x] = 192 } }
            CVPixelBufferUnlockBaseAddress(source, [])
            let output = engine.interpolate(DecodedVideoFrame(pixelBuffer: source,pts:Double(index)/30),
                sourceFPS:30,targetFPS:60,maxInputHeight:256)!
            precondition(output.last!.pixelBuffer === source)
            if index == 1 {
                let p = pixels(output[0].pixelBuffer)
                var mass = 0.0, weighted = 0.0
                for x in 350..<680 { let v=max(0,Double(p[500*1920+x])-64);mass+=v;weighted+=v*Double(x) }
                let center=weighted/mass
                print("Moving-object midpoint:",center,"expected 511.5")
                precondition(abs(center-511.5)<5,"Source-size reconstruction must preserve real motion interpolation")
            }
        }
        let file = RifeMetalFastInterpolator(model: .odfVFI)
        let capture = RifeMetalFastInterpolator(model: .odfVFI)
        let a = makeSource(), b = makeSource(), c = makeSource()
        precondition(file.interpolate(DecodedVideoFrame(pixelBuffer:a,pts:0),sourceFPS:24,targetFPS:48,maxInputHeight:192)!.count == 1)
        precondition(capture.interpolate(DecodedVideoFrame(pixelBuffer:a,pts:100),sourceFPS:30,targetFPS:60,maxInputHeight:256)!.count == 1)
        let fileFrames = file.interpolate(DecodedVideoFrame(pixelBuffer:b,pts:1.0/24),sourceFPS:24,targetFPS:48,maxInputHeight:192)!
        let captureFrames = capture.interpolate(DecodedVideoFrame(pixelBuffer:b,pts:100+1.0/30),sourceFPS:30,targetFPS:60,maxInputHeight:256)!
        precondition(abs(fileFrames[0].pts-1.0/48)<0.00001)
        precondition(abs(captureFrames[0].pts-(100+1.0/60))<0.00001)
        capture.discardPreviousFrame()
        let resumed = capture.interpolate(DecodedVideoFrame(pixelBuffer:c,pts:100.15),sourceFPS:30,targetFPS:60,maxInputHeight:256)!
        precondition(resumed.count == 1 && resumed[0].pixelBuffer === c)
        capture.reset()
        precondition(file.interpolate(DecodedVideoFrame(pixelBuffer:c,pts:2.0/24),sourceFPS:24,targetFPS:48,maxInputHeight:192)!.count == 2)
        precondition(file.snapshot.frames == 2 && capture.snapshot.frames == 0)
        print("PASS: independent ODF file24→48/capture30→60 histories and source dimensions")
        print("PASS: ODF-VFI 256 inference budget, full-resolution warp/cropped output, static detail, original identity and actual generated frames")
    }
}
