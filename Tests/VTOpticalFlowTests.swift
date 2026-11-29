import Foundation
import CoreVideo
import VideoToolbox
import CoreMedia
import QuartzCore

@main enum VTOpticalFlowTests {
    static let width = 1920, height = 1080
    static func pool(_ w: Int, _ h: Int, _ format: OSType) throws -> CVPixelBufferPool {
        try VTFlowRenderer.pool([kCVPixelBufferWidthKey as String:w,kCVPixelBufferHeightKey as String:h,
            kCVPixelBufferPixelFormatTypeKey as String:format])
    }
    static func source(full: Bool = false, dx: Int = 0, dy: Int = 0, smooth: Bool = false) throws -> CVPixelBuffer {
        let pb = try VTFlowRenderer.buffer(pool(width,height,full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        CVPixelBufferLockBaseAddress(pb,[]);defer{CVPixelBufferUnlockBaseAddress(pb,[])}
        let s=CVPixelBufferGetBytesPerRowOfPlane(pb,0),p=CVPixelBufferGetBaseAddressOfPlane(pb,0)!.assumingMemoryBound(to:UInt8.self)
        for y in 0..<height {for x in 0..<width {
            let xx=x-dx,yy=y-dy
            let value = smooth ? 120+Int(35*sin(Double(xx)/36)+35*cos(Double(yy)/27)+25*sin(Double(xx+yy)/61)) : 64+(((xx+10000)/3+(yy+10000)/3)%2)*128
            p[y*s+x]=UInt8(clamping:value)
        }}
        let cs=CVPixelBufferGetBytesPerRowOfPlane(pb,1),c=CVPixelBufferGetBaseAddressOfPlane(pb,1)!.assumingMemoryBound(to:UInt8.self)
        for y in 0..<height/2 {for x in 0..<width/2 {c[y*cs+x*2]=UInt8(96+((x-dx/2+10000)/40)%3*20);c[y*cs+x*2+1]=UInt8(104+((y-dy/2+10000)/40)%3*18)}}
        return pb
    }
    static func bytes(_ pb: CVPixelBuffer, plane: Int=0) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb,.readOnly);defer{CVPixelBufferUnlockBaseAddress(pb,.readOnly)}
        let h=CVPixelBufferGetHeightOfPlane(pb,plane),w=CVPixelBufferGetWidthOfPlane(pb,plane)*(plane==0 ? 1:2)
        let p=CVPixelBufferGetBaseAddressOfPlane(pb,plane)!.assumingMemoryBound(to:UInt8.self),s=CVPixelBufferGetBytesPerRowOfPlane(pb,plane)
        return (0..<h).flatMap{Array(UnsafeBufferPointer(start:p+$0*s,count:w))}
    }
    static func frame(_ pb: CVPixelBuffer,_ pts: Double,full: Bool=false) -> DecodedVideoFrame {
        DecodedVideoFrame(pixelBuffer:pb,pts:pts,isBT709:true,colorSpaceCode:1,isFullRange:full)
    }
    static func main() throws {
        guard #available(macOS 15.4, *) else {fatalError("macOS 15.4 required")}
        setbuf(stdout,nil)
        if CommandLine.arguments.count > 2 && CommandLine.arguments[1] == "--replay-only" {
            try replay(URL(fileURLWithPath:CommandLine.arguments[2])); return
        }
        try verifyVTUnits()
        try verifyAnalyticWarp()
        let input=try source(), original=bytes(input), originalUV=bytes(input,plane:1)
        for tier in [192,256,384,576] {
            let engine=VTOpticalFlowInterpolator()
            var times:[Double]=[]
            for i in 0..<6 {
                let start=CACurrentMediaTime()
                guard let result=engine.interpolate(frame(input,Double(i)/30),sourceFPS:30,targetFPS:60,maxInferenceHeight:tier) else {fatalError(engine.snapshot.status)}
                precondition(result.last!.pixelBuffer === input)
                if i>0 {
                    precondition(result.count==2 && result[0].isInterpolated && abs(result[0].pts-(Double(i)-0.5)/30)<1e-8)
                    let generated=bytes(result[0].pixelBuffer),chroma=bytes(result[0].pixelBuffer,plane:1)
                    let mae=zip(original,generated).reduce(0.0){$0+abs(Double($1.0)-Double($1.1))}/Double(original.count)
                    let uvMAE=zip(originalUV,chroma).reduce(0.0){$0+abs(Double($1.0)-Double($1.1))}/Double(originalUV.count)
                    print(String(format:"Static %dp source-size detail MAE %.4f chroma %.4f pair %.2fms",tier,mae,uvMAE,(CACurrentMediaTime()-start)*1000))
                    precondition(mae<16 && uvMAE<2,"Static fine detail must survive low-resolution flow")
                    if i>1 {times.append((CACurrentMediaTime()-start)*1000)}
                }
            }
            precondition(bytes(input)==original && bytes(input,plane:1)==originalUV)
            print("PASS tier",tier,"original identity/pixels, full-resolution luma/chroma; warm mean",times.reduce(0,+)/Double(times.count),"ms")
            engine.discardPreviousFrame()
            precondition(engine.interpolate(frame(input,10),sourceFPS:30,targetFPS:60,maxInferenceHeight:tier)!.count==1)
        }
        try verifyMotionAndHistory()
        try verifyPacked422AndSizes()
        if let input=CommandLine.arguments.dropFirst().first {try replay(URL(fileURLWithPath:input))}
        print("PASS: VT flow units/direction/padding, analytic warp, static detail, moving midpoint, independent histories and replay")
    }
    @available(macOS 15.4, *)
    static func verifyVTUnits() throws {
        for (w,h) in [(454,256),(1024,576)] {
            let config=VTOpticalFlowConfiguration(frameWidth:w,frameHeight:h,qualityPrioritization:.normal,revision:.revision1)!
            let sourcePool=try pool(w,h,kCVPixelFormatType_64RGBAHalf)
            let a=try VTFlowRenderer.buffer(sourcePool),b=try VTFlowRenderer.buffer(sourcePool)
            for (pb,dx,dy) in [(a,0,0),(b,20,-12)] {
                CVPixelBufferLockBaseAddress(pb,[])
                let s=CVPixelBufferGetBytesPerRow(pb)/2,p=CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to:Float16.self)
                for y in 0..<h {for x in 0..<w {
                    let xx=Double(x-dx),yy=Double(y-dy)
                    let v=Float16(0.45+0.15*sin(xx/11)+0.15*cos(yy/9)+0.1*sin((xx+yy)/17))
                    for ch in 0..<3 {p[y*s+x*4+ch]=v};p[y*s+x*4+3]=1
                }}
                CVPixelBufferUnlockBaseAddress(pb,[])
            }
            let flowPool=try VTFlowRenderer.pool(config.destinationPixelBufferAttributes)
            let f=try VTFlowRenderer.buffer(flowPool),bwd=try VTFlowRenderer.buffer(flowPool)
            let processor=VTFrameProcessor();try processor.startSession(configuration:config)
            let params=VTOpticalFlowParameters(sourceFrame:VTFrameProcessorFrame(buffer:a,presentationTimeStamp:.zero)!,nextFrame:VTFrameProcessorFrame(buffer:b,presentationTimeStamp:CMTime(value:1,timescale:30))!,submissionMode:.random,destinationOpticalFlow:VTFrameProcessorOpticalFlow(forwardFlow:f,backwardFlow:bwd)!)!
            let done=DispatchSemaphore(value:0);var failure:Error?
            processor.process(parameters:params){_,error in failure=error;done.signal()};done.wait();if let failure{throw failure}
            for (pb,sign) in [(f,Float(1)),(bwd,Float(-1))] {
                CVPixelBufferLockBaseAddress(pb,.readOnly)
                let s=CVPixelBufferGetBytesPerRow(pb)/2,p=CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to:Float16.self)
                var xs:[Float]=[],ys:[Float]=[]
                // Only the top-left quarter-input viewport is image data. The
                // rest of Apple's allocated raster is right/bottom padding.
                for y in h/16..<h*3/16 {for x in w/16..<w*3/16 {xs.append(Float(p[y*s+x*2]));ys.append(Float(p[y*s+x*2+1]))}}
                let x=xs.sorted()[xs.count/2],y=ys.sorted()[ys.count/2]
                print("VT signed translation",w,h,"flow median",x,y,"expected",5*sign,-3*sign)
                precondition(abs(x-5*sign)<0.6 && abs(y+3*sign)<0.6,"Revision 1 flow mapping changed")
                CVPixelBufferUnlockBaseAddress(pb,.readOnly)
            }
            processor.endSession()
        }
    }
    static func verifyAnalyticWarp() throws {
        let inferW=454,inferH=256,fw=180,fh=135
        let a=try source(smooth:true),b=try source(dx:24,dy:-16,smooth:true),truth=try source(dx:12,dy:-8,smooth:true)
        let fp=try pool(fw,fh,kCVPixelFormatType_TwoComponent16Half)
        let f=try VTFlowRenderer.buffer(fp),back=try VTFlowRenderer.buffer(fp)
        for (pb,sign) in [(f,Float(1)),(back,Float(-1))] {
            CVPixelBufferLockBaseAddress(pb,[])
            let s=CVPixelBufferGetBytesPerRow(pb)/2,p=CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to:Float16.self)
            for y in 0..<fh {for x in 0..<fw {
                p[y*s+x*2]=Float16(x<inferW/4 && y<inferH/4 ? sign*24*Float(inferW)/Float(width)/4 : 1000)
                p[y*s+x*2+1]=Float16(x<inferW/4 && y<inferH/4 ? sign * -16*Float(inferH)/Float(height)/4 : 1000)
            }}
            CVPixelBufferUnlockBaseAddress(pb,[])
        }
        let renderer=try VTFlowRenderer(matrix:1,fullRange:false)
        let output=try VTFlowRenderer.buffer(pool(width,height,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        let command=try renderer.commandBuffer()
        let refs=try renderer.encodeMidpoint(previous:a,current:b,forward:f,backward:back,inferenceWidth:inferW,inferenceHeight:inferH,output:output,command:command)
        try renderer.finish(command,references:refs)
        let generated=bytes(output),expected=bytes(truth)
        var error=0.0,count=0
        for y in 64..<height-64 {for x in 64..<width-64 {let k=y*width+x;error+=abs(Double(generated[k])-Double(expected[k]));count+=1}}
        print("Analytic signed XY midpoint MAE",error/Double(count))
        precondition(error/Double(count)<0.6,"Correct inverse warp, aspect scaling and padding are required")
        // Zero flow must keep all original pixels including full-range chroma.
        for full in [false,true] {
            for pb in [f,back] {CVPixelBufferLockBaseAddress(pb,[]);memset(CVPixelBufferGetBaseAddress(pb)!,0,CVPixelBufferGetBytesPerRow(pb)*fh);CVPixelBufferUnlockBaseAddress(pb,[])}
            let input=try source(full:full),out=try VTFlowRenderer.buffer(pool(width,height,full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
            let renderer=try VTFlowRenderer(matrix:1,fullRange:full),cmd=try renderer.commandBuffer()
            let refs=try renderer.encodeMidpoint(previous:input,current:input,forward:f,backward:back,inferenceWidth:inferW,inferenceHeight:inferH,output:out,command:cmd)
            try renderer.finish(cmd,references:refs)
            precondition(bytes(out)==bytes(input) && bytes(out,plane:1)==bytes(input,plane:1),"Zero-motion whole-frame resampling must be pixel-exact in both ranges")
        }
        print("PASS: analytic warp and pixel-exact zero flow, video/full range luma/chroma")
    }
    static func verifyMotionAndHistory() throws {
        let file=VTOpticalFlowInterpolator(),capture=VTOpticalFlowInterpolator()
        let a=try source(smooth:true),b=try source(dx:32,dy:-16,smooth:true),truth=bytes(try source(dx:16,dy:-8,smooth:true))
        precondition(file.interpolate(frame(a,0),sourceFPS:24,targetFPS:48,maxInferenceHeight:256)!.count==1)
        precondition(capture.interpolate(frame(a,10),sourceFPS:30,targetFPS:60,maxInferenceHeight:256)!.count==1)
        let output=capture.interpolate(frame(b,10+1.0/30),sourceFPS:30,targetFPS:60,maxInferenceHeight:256)!
        let generated=bytes(output[0].pixelBuffer),pa=bytes(a),pb=bytes(b)
        var error=0.0,blendError=0.0,sourceError=0.0,n=0
        for y in 150..<height-150 {for x in 150..<width-150 {let k=y*width+x;error+=abs(Double(generated[k])-Double(truth[k]));blendError+=abs((Double(pa[k])+Double(pb[k]))/2-Double(truth[k]));sourceError+=abs(Double(pb[k])-Double(truth[k]));n+=1}}
        print("Motion midpoint MAE",error/Double(n),"unwarped blend",blendError/Double(n),"current source",sourceError/Double(n))
        precondition(error<blendError*0.6 && error<sourceError*0.6,"Actual VT flow must improve real intermediate motion")
        capture.discardPreviousFrame()
        precondition(capture.interpolate(frame(a,11),sourceFPS:30,targetFPS:60,maxInferenceHeight:256)!.count==1)
        precondition(file.interpolate(frame(b,1.0/24),sourceFPS:24,targetFPS:48,maxInferenceHeight:256)!.count==2)
        precondition(file.interpolate(frame(a,1),sourceFPS:24,targetFPS:48,maxInferenceHeight:256)!.count==1,"A timestamp discontinuity must reset pair and VT cache")
        precondition(file.interpolate(frame(a,2),sourceFPS:24,targetFPS:60,maxInferenceHeight:256)==nil)
        precondition(file.interpolate(frame(b,2+1.0/24),sourceFPS:24,targetFPS:48,maxInferenceHeight:256)!.count==1,"Unsupported rates must invalidate history")
        print("PASS: genuine motion, independent file/capture histories, gaps and fallback")
    }
    static func verifyPacked422AndSizes() throws {
        let input=try source(),y=bytes(input),uv=bytes(input,plane:1)
        let packed=try VTFlowRenderer.buffer(pool(width,height,kCVPixelFormatType_422YpCbCr8_yuvs))
        CVPixelBufferLockBaseAddress(packed,[])
        let rowStride=CVPixelBufferGetBytesPerRow(packed),p=CVPixelBufferGetBaseAddress(packed)!.assumingMemoryBound(to:UInt8.self)
        for row in 0..<height {for x in stride(from:0,to:width,by:2) {
            let k=row*rowStride+x*2,c=(row/2)*width+x
            p[k]=y[row*width+x];p[k+1]=uv[c];p[k+2]=y[row*width+x+1];p[k+3]=uv[c+1]
        }}
        CVPixelBufferUnlockBaseAddress(packed,[])
        let engine=VTOpticalFlowInterpolator()
        precondition(engine.interpolate(frame(packed,0),sourceFPS:30,targetFPS:60,maxInferenceHeight:384)!.count==1)
        let result=engine.interpolate(frame(packed,1.0/30),sourceFPS:30,targetFPS:60,maxInferenceHeight:384)!
        precondition(result.count==2 && result.last!.pixelBuffer === packed)
        precondition(CVPixelBufferGetWidth(result[0].pixelBuffer)==width && CVPixelBufferGetHeight(result[0].pixelBuffer)==height)
        CVPixelBufferLockBaseAddress(packed,.readOnly)
        for row in 0..<height {for x in stride(from:0,to:width,by:2) {
            let k=row*rowStride+x*2,c=(row/2)*width+x
            precondition(p[k]==y[row*width+x] && p[k+1]==uv[c] && p[k+2]==y[row*width+x+1] && p[k+3]==uv[c+1])
        }}
        CVPixelBufferUnlockBaseAddress(packed,.readOnly)
        // Geometry changes rebuild both pools and VT caches. Exercise 1440p
        // and 4K output without claiming real capture negotiation support.
        for (w,h) in [(2560,1440),(3840,2160)] {
            let pb=try VTFlowRenderer.buffer(pool(w,h,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
            CVPixelBufferLockBaseAddress(pb,[])
            memset(CVPixelBufferGetBaseAddressOfPlane(pb,0)!,100,CVPixelBufferGetBytesPerRowOfPlane(pb,0)*h)
            memset(CVPixelBufferGetBaseAddressOfPlane(pb,1)!,128,CVPixelBufferGetBytesPerRowOfPlane(pb,1)*h/2)
            CVPixelBufferUnlockBaseAddress(pb,[])
            precondition(engine.interpolate(frame(pb,1,full:true),sourceFPS:30,targetFPS:60,maxInferenceHeight:384)!.count==1)
            let out=engine.interpolate(frame(pb,1+1.0/30,full:true),sourceFPS:30,targetFPS:60,maxInferenceHeight:384)!
            precondition(out.count==2 && CVPixelBufferGetWidth(out[0].pixelBuffer)==w && CVPixelBufferGetHeight(out[0].pixelBuffer)==h && out[0].isFullRange)
            let pixels=bytes(out[0].pixelBuffer)
            precondition(pixels.allSatisfy{abs(Int($0)-100)<=1})
        }
        print("PASS: YUVS original pixels/identity, 1440p/4K source-size output, format changes and full range")
    }
    static func replay(_ input: URL) throws {
        let meta=try JSONSerialization.jsonObject(with:Data(contentsOf:input.appendingPathComponent("source-0.json"))) as! [String:Any]
        let w=meta["width"] as! Int,h=meta["height"] as! Int,full=meta["fullRange"] as! Bool,matrix=(meta["colorSpaceCode"] as! NSNumber).int32Value
        var frames:[DecodedVideoFrame]=[]
        for index in 0..<16 {
            let data=try Data(contentsOf:input.appendingPathComponent("source-\(index).nv12"))
            precondition(data.count==w*h*3/2)
            let b=try VTFlowRenderer.buffer(pool(w,h,full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
            CVPixelBufferLockBaseAddress(b,[])
            data.withUnsafeBytes{raw in for plane in 0..<2 {let rows=plane==0 ? h:h/2,offset=plane==0 ? 0:w*h,s=CVPixelBufferGetBytesPerRowOfPlane(b,plane),p=CVPixelBufferGetBaseAddressOfPlane(b,plane)!;for y in 0..<rows {memcpy(p+y*s,raw.baseAddress!+offset+y*w,w)}}}
            CVPixelBufferUnlockBaseAddress(b,[])
            frames.append(DecodedVideoFrame(pixelBuffer:b,pts:Double(index)/30,isBT709:matrix != 0,colorSpaceCode:matrix,isFullRange:full))
        }
        let sources=frames.map{bytes($0.pixelBuffer)}
        for tier in [192,256,384,480,576,720] {
            let engine=VTOpticalFlowInterpolator();var times:[Double]=[],error=0.0,count=0
            for i in frames.indices {
                let start=CACurrentMediaTime()
                guard let result=engine.interpolate(frames[i],sourceFPS:30,targetFPS:60,maxInferenceHeight:tier) else {fatalError(engine.snapshot.status)}
                if i>2{times.append((CACurrentMediaTime()-start)*1000)}
                precondition(result.last!.pixelBuffer === frames[i].pixelBuffer)
                if i==0{continue}
                let p=bytes(result[0].pixelBuffer)
                for y in 2..<h-2 {for x in 2..<w-2 {let k=y*w+x,a=Int(sources[i-1][k]),b=Int(sources[i][k]);if abs(a-b)>2{continue};let contrast=max(abs(a-Int(sources[i-1][k-2])),abs(a-Int(sources[i-1][k+2])),abs(a-Int(sources[i-1][k-w*2])),abs(a-Int(sources[i-1][k+w*2])));if contrast<24{continue};error+=abs(Double(p[k])-Double(a+b)*0.5);count+=1}}
            }
            print(String(format:"Replay VT flow %dp: stable-edge MAE %.4f /255 samples %d, warm pair mean %.3fms p95 %.3fms",tier,error/Double(max(1,count)),count,times.reduce(0,+)/Double(times.count),times.sorted()[Int(Double(times.count-1)*0.95)]))
            print(engine.snapshot.status)
        }
    }
}
