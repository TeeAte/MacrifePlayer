import Foundation
import CoreVideo
import CoreMedia
import VideoToolbox
import Metal
import QuartzCore

/// Image-only experimental interpolation: VT estimates bidirectional flow;
/// Metal reconstructs the midpoint exclusively from full-resolution NV12.
/// Each input pipeline owns a separate session, pair and processing window.
final class VTOpticalFlowInterpolator {
    private let processingLock = NSLock()
    private let statsLock = NSLock()
    private var storage: AnyObject?
    private var key = ""
    private var failures: [String: String] = [:]
    private var generated = 0
    private var window = InterpolationProcessingWindow()
    private var status = "VT 光流待命"
    private var active = false

    var snapshot: (frames: Int, status: String, processingSeconds: Double, active: Bool) {
        statsLock.lock(); defer { statsLock.unlock() }
        return (generated, status, window.estimate, active)
    }

    func reset() {
        processingLock.lock(); defer { processingLock.unlock() }
        storage = nil; key = ""; failures.removeAll()
        statsLock.lock(); defer { statsLock.unlock() }
        generated = 0; window.reset(); status = "VT 光流待命"; active = false
    }

    func discardPreviousFrame() {
        processingLock.lock(); defer { processingLock.unlock() }
        if #available(macOS 15.4, *) { (storage as? VTOpticalFlowSession)?.discardPreviousFrame() }
    }

    /// nil means unsupported/failed; PlaybackEngine continues through real RIFE.
    func interpolate(_ frame: DecodedVideoFrame, sourceFPS: Double, targetFPS: Double,
                     maxInferenceHeight: Int) -> [DecodedVideoFrame]? {
        processingLock.lock(); defer { processingLock.unlock() }
        guard #available(macOS 15.4, *) else {
            setStatus("VT 光流需要 macOS 15.4，使用 RIFE 回退"); return nil
        }
        guard AppleLowLatencyInterpolator.supports(sourceFPS: sourceFPS, targetFPS: targetFPS), !frame.isHDR else {
            (storage as? VTOpticalFlowSession)?.discardPreviousFrame()
            setStatus("VT 光流仅支持 SDR 2X，使用 RIFE 回退"); return nil
        }
        let pb = frame.pixelBuffer, format = CVPixelBufferGetPixelFormatType(pb)
        guard [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
               kCVPixelFormatType_422YpCbCr8_yuvs].contains(format) else {
            (storage as? VTOpticalFlowSession)?.discardPreviousFrame()
            setStatus("VT 光流不支持当前像素格式，使用 RIFE 回退"); return nil
        }
        let nextKey = "\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))|\(format)|\(frame.isFullRange)|\(frame.colorSpaceCode)|\(frame.transferFunction)|\(maxInferenceHeight)"
        if let failure = failures[nextKey] { setStatus(failure); return nil }
        do {
            if key != nextKey {
                storage = nil; key = ""
                storage = try VTOpticalFlowSession(sourceWidth: CVPixelBufferGetWidth(pb), sourceHeight: CVPixelBufferGetHeight(pb),
                    maxInferenceHeight: maxInferenceHeight, fullRange: frame.isFullRange, matrix: frame.colorSpaceCode)
                key = nextKey
                statsLock.lock(); window.reset(); statsLock.unlock()
            }
            guard let session = storage as? VTOpticalFlowSession else { return nil }
            let start = CACurrentMediaTime()
            let frames = try session.interpolate(frame, maximumGap: min(0.15, 3 / sourceFPS), expectedStep: 1 / sourceFPS)
            let count = frames.filter(\.isInterpolated).count
            statsLock.lock()
            generated += count; active = true
            if count > 0 { window.record(CACurrentMediaTime() - start) }
            status = "VT 光流 \(session.width)×\(session.height) · 原尺寸合成 \(CVPixelBufferGetWidth(pb))×\(CVPixelBufferGetHeight(pb))"
                + (count > 0 ? String(format: " · 最近 %.1f ms", window.estimate * 1000) : " · 等待帧对")
            statsLock.unlock()
            return frames
        } catch {
            storage = nil; key = ""
            let failure = "VT 光流不可用，使用 RIFE 回退：\(error.localizedDescription)"
            failures[nextKey] = failure; setStatus(failure)
            NSLog("[VTOpticalFlow] %@", error.localizedDescription)
            return nil
        }
    }

    private func setStatus(_ text: String) {
        statsLock.lock(); status = text; active = false; statsLock.unlock()
    }
}

@available(macOS 15.4, *)
private final class VTOpticalFlowSession {
    let width: Int
    let height: Int
    private let processor = VTFrameProcessor()
    private let renderer: VTFlowRenderer
    private let sourcePool: CVPixelBufferPool
    private let outputPool: CVPixelBufferPool
    private let forward: CVPixelBuffer
    private let backward: CVPixelBuffer
    private let flow: VTFrameProcessorOpticalFlow
    private let packed422 = Packed422GPUConverter()
    private var previous: (frame: DecodedVideoFrame, detail: CVPixelBuffer, small: CVPixelBuffer)?
    private var sequential = false

    init(sourceWidth: Int, sourceHeight: Int, maxInferenceHeight: Int, fullRange: Bool, matrix: Int32) throws {
        guard VTOpticalFlowConfiguration.isSupported else { throw VTFlowError.unavailable("系统不支持 VT 光流") }
        let size = InferenceGeometry.fit(sourceWidth: sourceWidth, sourceHeight: sourceHeight, maxHeight: maxInferenceHeight)
        width = size.width; height = size.height
        guard let config = VTOpticalFlowConfiguration(frameWidth: width, frameHeight: height,
            qualityPrioritization: .normal, revision: .revision1) else { throw VTFlowError.unavailable("不支持该光流尺寸") }
        var attributes = config.sourcePixelBufferAttributes
        // VT Revision 1 advertises an array of supported formats. Resolve it
        // explicitly; CVPixelBufferPool requires a single OSType.
        guard config.supportedPixelFormats.contains(kCVPixelFormatType_64RGBAHalf) else {
            throw VTFlowError.unavailable("系统不支持 RGBAHalf 光流输入")
        }
        attributes[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_64RGBAHalf
        sourcePool = try VTFlowRenderer.pool(attributes)
        let flowPool = try VTFlowRenderer.pool(config.destinationPixelBufferAttributes)
        forward = try VTFlowRenderer.buffer(flowPool); backward = try VTFlowRenderer.buffer(flowPool)
        guard CVPixelBufferGetPixelFormatType(forward) == kCVPixelFormatType_TwoComponent16Half,
              let flow = VTFrameProcessorOpticalFlow(forwardFlow: forward, backwardFlow: backward) else {
            throw VTFlowError.unavailable("不支持该光流输出格式")
        }
        self.flow = flow
        outputPool = try VTFlowRenderer.pool([
            kCVPixelBufferWidthKey as String: sourceWidth, kCVPixelBufferHeightKey as String: sourceHeight,
            kCVPixelBufferPixelFormatTypeKey as String: fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        renderer = try VTFlowRenderer(matrix: matrix, fullRange: fullRange)
        try processor.startSession(configuration: config)
        NSLog("[VTOpticalFlow] 推理 %dx%d，光流缓冲 %dx%d（Revision 1 四分之一像素位移，含填充），原尺寸合成 %dx%d",
            width, height, CVPixelBufferGetWidth(forward), CVPixelBufferGetHeight(forward), sourceWidth, sourceHeight)
    }

    deinit { processor.endSession() }
    func discardPreviousFrame() { previous = nil; sequential = false }

    func interpolate(_ frame: DecodedVideoFrame, maximumGap: Double, expectedStep: Double) throws -> [DecodedVideoFrame] {
        let command = try renderer.commandBuffer()
        let detail: CVPixelBuffer
        var references: [CVMetalTexture] = []
        if CVPixelBufferGetPixelFormatType(frame.pixelBuffer) == kCVPixelFormatType_422YpCbCr8_yuvs {
            let converted = try packed422.encode(frame.pixelBuffer, fullRange: frame.isFullRange, command: command)
            detail = converted.buffer
            references = converted.references
        } else {
            detail = frame.pixelBuffer
        }
        let small = try VTFlowRenderer.buffer(sourcePool)
        references += try renderer.encodeInput(detail, to: small, command: command)
        guard let prior = previous, frame.pts - prior.frame.pts > 0.001,
              frame.pts - prior.frame.pts < maximumGap else {
            try renderer.finish(command, references: references)
            sequential = false; previous = (frame, detail, small)
            return [frame]
        }
        guard let a = VTFrameProcessorFrame(buffer: prior.small, presentationTimeStamp: CMTime(seconds: prior.frame.pts, preferredTimescale: 600_000)),
              let b = VTFrameProcessorFrame(buffer: small, presentationTimeStamp: CMTime(seconds: frame.pts, preferredTimescale: 600_000)),
              let parameters = VTOpticalFlowParameters(sourceFrame: a, nextFrame: b,
                submissionMode: sequential && frame.pts - prior.frame.pts < expectedStep * 1.5 ? .sequential : .random,
                destinationOpticalFlow: flow) else { throw VTFlowError.encoding }
        // Preparation, VT optical flow and original-size warp run in one batch.
        // The worker owns one pair; no extra lookahead or unbounded GPU queue.
        processor.process(with: command, parameters: parameters)
        let output = try VTFlowRenderer.buffer(outputPool)
        references += try renderer.encodeMidpoint(previous: prior.detail, current: detail,
            forward: forward, backward: backward, inferenceWidth: width, inferenceHeight: height,
            output: output, command: command)
        try withExtendedLifetime((parameters, frame, prior, detail, small, output, flow)) {
            try renderer.finish(command, references: references)
        }
        for name in [kCVImageBufferYCbCrMatrixKey, kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferChromaLocationTopFieldKey] {
            if let value = CVBufferCopyAttachment(detail, name, nil) { CVBufferSetAttachment(output, name, value, .shouldPropagate) }
        }
        previous = (frame, detail, small); sequential = true
        let middle = DecodedVideoFrame(pixelBuffer: output, pts: (prior.frame.pts + frame.pts) * 0.5,
            isBT709: frame.isBT709, colorSpaceCode: frame.colorSpaceCode, isFullRange: frame.isFullRange,
            isInterpolated: true, transferFunction: frame.transferFunction, peakNits: frame.peakNits)
        return [middle, frame]
    }
}

/// Shared by production and analytic flow tests. All motion is global image
/// flow; there are no text classifiers, source-replacement masks or HUD ROIs.
final class VTFlowRenderer {
    private let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let inputPipeline: MTLComputePipelineState
    private let midpointPipeline: MTLComputePipelineState
    private let solvePipeline: MTLComputePipelineState
    private var solutionSize = SIMD2<Int>(0, 0)
    private var displacements: MTLTexture?
    private var confidence: MTLTexture?
    private var matrix: Int32
    private var fullRange: UInt32

    init(matrix: Int32, fullRange: Bool) throws {
        self.matrix = matrix; self.fullRange = fullRange ? 1 : 0
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw VTFlowError.encoding }
        self.queue = queue
        var cache: CVMetalTextureCache?
        try Self.check(CVMetalTextureCacheCreate(nil, nil, device, nil, &cache))
        guard let cache else { throw VTFlowError.encoding }; self.cache = cache
        let options = MTLCompileOptions(); options.mathMode = .safe
        let library = try device.makeLibrary(source: Self.shader, options: options)
        guard let input = library.makeFunction(name: "vt_flow_input"),
              let solve = library.makeFunction(name: "vt_flow_solve"),
              let midpoint = library.makeFunction(name: "vt_flow_midpoint") else { throw VTFlowError.encoding }
        inputPipeline = try device.makeComputePipelineState(function: input)
        midpointPipeline = try device.makeComputePipelineState(function: midpoint)
        solvePipeline = try device.makeComputePipelineState(function: solve)
    }

    func commandBuffer() throws -> MTLCommandBuffer {
        guard let command = queue.makeCommandBuffer() else { throw VTFlowError.encoding }; return command
    }

    func encodeInput(_ input: CVPixelBuffer, to output: CVPixelBuffer, command: MTLCommandBuffer) throws -> [CVMetalTexture] {
        var references: [CVMetalTexture] = []
        let images = try [texture(input, plane: 0, format: .r8Unorm, references: &references),
            texture(input, plane: 1, format: .rg8Unorm, references: &references),
            texture(output, plane: 0, format: .rgba16Float, references: &references)]
        guard let encoder = command.makeComputeCommandEncoder() else { throw VTFlowError.encoding }
        encoder.setComputePipelineState(inputPipeline)
        for (i, t) in images.enumerated() { encoder.setTexture(t, index: i) }
        encoder.setBytes(&matrix, length: 4, index: 0); encoder.setBytes(&fullRange, length: 4, index: 1)
        dispatch(encoder, width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        encoder.endEncoding(); return references
    }

    func encodeMidpoint(previous: CVPixelBuffer, current: CVPixelBuffer, forward: CVPixelBuffer, backward: CVPixelBuffer,
                        inferenceWidth: Int, inferenceHeight: Int, output: CVPixelBuffer, command: MTLCommandBuffer) throws -> [CVMetalTexture] {
        // Solve inverse motion and visibility once on the inference grid.
        // Full-size rendering only interpolates the displacement field and
        // samples original Y/UV; it never scales a low-resolution image.
        let size = SIMD2<Int>(inferenceWidth, inferenceHeight)
        if solutionSize != size {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                width: inferenceWidth, height: inferenceHeight, mipmapped: false)
            descriptor.storageMode = .private; descriptor.usage = [.shaderRead, .shaderWrite]
            guard let displacement = queue.device.makeTexture(descriptor: descriptor) else { throw VTFlowError.encoding }
            descriptor.pixelFormat = .rg32Float
            guard let weights = queue.device.makeTexture(descriptor: descriptor) else { throw VTFlowError.encoding }
            displacements = displacement; confidence = weights; solutionSize = size
        }
        guard let displacements, let confidence else { throw VTFlowError.encoding }
        var references: [CVMetalTexture] = []
        let forwardTexture = try texture(forward, plane: 0, format: .rg16Float, references: &references)
        let backwardTexture = try texture(backward, plane: 0, format: .rg16Float, references: &references)
        var inference = SIMD2<Float>(Float(inferenceWidth), Float(inferenceHeight))
        guard let solve = command.makeComputeCommandEncoder() else { throw VTFlowError.encoding }
        solve.setComputePipelineState(solvePipeline)
        solve.setTexture(forwardTexture, index: 0); solve.setTexture(backwardTexture, index: 1)
        solve.setTexture(displacements, index: 2); solve.setTexture(confidence, index: 3)
        solve.setBytes(&inference, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        dispatch(solve, width: inferenceWidth, height: inferenceHeight)
        solve.endEncoding()
        let images = try [texture(previous, plane: 0, format: .r8Unorm, references: &references),
            texture(previous, plane: 1, format: .rg8Unorm, references: &references),
            texture(current, plane: 0, format: .r8Unorm, references: &references),
            texture(current, plane: 1, format: .rg8Unorm, references: &references),
            displacements, confidence,
            texture(output, plane: 0, format: .r8Unorm, references: &references),
            texture(output, plane: 1, format: .rg8Unorm, references: &references)]
        guard let encoder = command.makeComputeCommandEncoder() else { throw VTFlowError.encoding }
        encoder.setComputePipelineState(midpointPipeline)
        for (i, t) in images.enumerated() { encoder.setTexture(t, index: i) }
        dispatch(encoder, width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        encoder.endEncoding(); return references
    }

    func finish(_ command: MTLCommandBuffer, references: [CVMetalTexture]) throws {
        command.commit(); command.waitUntilCompleted()
        withExtendedLifetime(references) {}
        guard command.status == .completed else { throw command.error ?? VTFlowError.encoding }
    }

    private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, references: inout [CVMetalTexture]) throws -> MTLTexture {
        let planar = CVPixelBufferIsPlanar(buffer)
        let w = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
        let h = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
        var reference: CVMetalTexture?
        try Self.check(CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, w, h, plane, &reference))
        guard let reference, let texture = CVMetalTextureGetTexture(reference) else { throw VTFlowError.encoding }
        references.append(reference); return texture
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, width: Int, height: Int) {
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    }

    static func pool(_ attributes: [String: Any]) throws -> CVPixelBufferPool {
        var attrs = attributes
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [:]
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        var pool: CVPixelBufferPool?
        try check(CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool))
        guard let pool else { throw VTFlowError.encoding }; return pool
    }
    static func buffer(_ pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        try check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer))
        guard let buffer else { throw VTFlowError.encoding }; return buffer
    }
    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw VTFlowError.unavailable("系统处理错误 \(status)") }
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    // Full FP32 bilinear arithmetic avoids hardware's quantized lerp weights
    // turning tiny static-flow variations into alternating fine-detail blur.
    float4 read_linear(texture2d<float,access::read> image, float2 uv) {
        float2 size=float2(image.get_width(),image.get_height());
        float2 p=clamp(uv*size-0.5f,float2(0),size-1);
        uint2 lo=uint2(floor(p)),hi=min(lo+1,uint2(size)-1);
        float2 f=fract(p);
        return mix(mix(image.read(lo),image.read(uint2(hi.x,lo.y)),f.x),
                   mix(image.read(uint2(lo.x,hi.y)),image.read(hi),f.x),f.y);
    }
    float4 downsample(texture2d<float,access::read> image,float2 uv,float2 outputSize) {
        if (image.get_width()<=outputSize.x && image.get_height()<=outputSize.y) return read_linear(image,uv);
        float4 v=0;
        for (int y=0;y<4;++y) for (int x=0;x<4;++x)
            v+=read_linear(image,uv+(float2(x,y)/4.0f-0.375f)/outputSize);
        return v/16.0f;
    }
    kernel void vt_flow_input(texture2d<float,access::read> y [[texture(0)]],
        texture2d<float,access::read> uv [[texture(1)]],texture2d<float,access::write> rgb [[texture(2)]],
        constant int &matrix [[buffer(0)]],constant uint &full [[buffer(1)]],uint2 p [[thread_position_in_grid]]) {
        if (p.x>=rgb.get_width() || p.y>=rgb.get_height()) return;
        float2 size=float2(rgb.get_width(),rgb.get_height()),coord=(float2(p)+0.5f)/size;
        float l=downsample(y,coord,size).r;
        float2 c=downsample(uv,coord,size).rg-128.0f/255;
        if (!full) {l=(l-16.0f/255)*255.0f/219;c*=255.0f/224;}
        float kr=matrix==0 ? 0.299f : (matrix==2 ? 0.2627f : 0.2126f);
        float kb=matrix==0 ? 0.114f : (matrix==2 ? 0.0593f : 0.0722f);
        float r=l+2*(1-kr)*c.y,b=l+2*(1-kb)*c.x;
        float g=(l-kr*r-kb*b)/(1-kr-kb);
        rgb.write(float4(clamp(float3(r,g,b),0.0f,1.0f),1),p);
    }
    // VT optical-flow Revision 1 stores displacements in quarter-input-pixel
    // units on a quarter-input grid. The allocated raster includes right/bottom
    // padding, NOT a normalized flow image covering the source. Verified with
    // signed translations at multiple input sizes by VTOpticalFlowTests.
    float2 flow_at(texture2d<float,access::read> field,float2 uv,float2 infer) {
        float2 grid=infer*0.25f;
        float2 coord=clamp(uv*grid,float2(0.5f),max(float2(0.5f),grid-0.5f));
        float2 d=read_linear(field,coord/float2(field.get_width(),field.get_height())).rg*4.0f;
        return all(isfinite(d)) ? d/infer : float2(0);
    }
    float valid(float2 p) {return all(p>=0.0f) && all(p<=1.0f) ? 1.0f : 0.0f;}
    float4 locations(float2 uv,texture2d<float,access::read> f,texture2d<float,access::read> b,float2 infer) {
        float2 a=uv,c=uv;
        // Invert the source->target flow to sample each original at t=0.5.
        for (int i=0;i<4;++i) {a=uv-0.5f*flow_at(f,a,infer);c=uv-0.5f*flow_at(b,c,infer);}
        return float4(a,c);
    }
    float2 weights(float4 coords,texture2d<float,access::read> f,texture2d<float,access::read> b,float2 infer) {
        float2 af=flow_at(f,coords.xy,infer),cb=flow_at(b,coords.zw,infer);
        float e0=length((af+flow_at(b,coords.xy+af,infer))*infer);
        float e1=length((cb+flow_at(f,coords.zw+cb,infer))*infer);
        float2 w=float2(valid(coords.xy)/(1+e0),valid(coords.zw)/(1+e1));
        return w.x+w.y>0.00001f ? w/(w.x+w.y) : float2(0.5f);
    }
    kernel void vt_flow_solve(texture2d<float,access::read> f [[texture(0)]],texture2d<float,access::read> b [[texture(1)]],
        texture2d<float,access::write> displacement [[texture(2)]],texture2d<float,access::write> confidence [[texture(3)]],
        constant float2 &infer [[buffer(0)]],uint2 p [[thread_position_in_grid]]) {
        if (p.x>=displacement.get_width() || p.y>=displacement.get_height()) return;
        float2 uv=(float2(p)+0.5f)/infer;
        float4 q=locations(uv,f,b,infer);
        displacement.write(q-float4(uv,uv),p);
        confidence.write(float4(weights(q,f,b,infer),0,1),p);
    }
    kernel void vt_flow_midpoint(texture2d<float,access::read> y0 [[texture(0)]],texture2d<float,access::read> uv0 [[texture(1)]],
        texture2d<float,access::read> y1 [[texture(2)]],texture2d<float,access::read> uv1 [[texture(3)]],
        texture2d<float,access::read> displacement [[texture(4)]],texture2d<float,access::read> confidence [[texture(5)]],
        texture2d<float,access::write> yo [[texture(6)]],texture2d<float,access::write> uvo [[texture(7)]],uint2 p [[thread_position_in_grid]]) {
        if (p.x>=yo.get_width() || p.y>=yo.get_height()) return;
        float2 coord=(float2(p)+0.5f)/float2(yo.get_width(),yo.get_height());
        float4 q=read_linear(displacement,coord)+float4(coord,coord);
        float2 w=read_linear(confidence,coord).rg;
        yo.write(float4(read_linear(y0,q.xy).r*w.x+read_linear(y1,q.zw).r*w.y,0,0,1),p);
        if (p.x<uvo.get_width() && p.y<uvo.get_height()) {
            coord=(float2(p)+0.5f)/float2(uvo.get_width(),uvo.get_height());
            q=read_linear(displacement,coord)+float4(coord,coord);w=read_linear(confidence,coord).rg;
            float2 chroma=read_linear(uv0,q.xy).rg*w.x+read_linear(uv1,q.zw).rg*w.y;
            uvo.write(float4(chroma,0,1),p);
        }
    }
    """
}

private enum VTFlowError: LocalizedError {
    case encoding, unavailable(String)
    var errorDescription: String? {
        switch self {
        case .encoding: return "VT 光流 / Metal 缓冲编码失败"
        case .unavailable(let reason): return reason
        }
    }
}
