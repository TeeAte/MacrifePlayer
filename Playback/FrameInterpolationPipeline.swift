import Foundation

/// Each source owns its model sessions, pair history, format converter and
/// settings. Only backend implementations are shared between the two routes.
final class FrameInterpolationPipeline {
    let inputKind: PlaybackInputKind
    let settings: PlaybackSettings
    let fallback = RIFEInterpolationEngine()
    let apple = AppleLowLatencyInterpolator()
    let vtFlow = VTOpticalFlowInterpolator()
    let metalFX = MetalFXCaptureInterpolator()
    let rifeMetal = RifeMetalFastInterpolator()
    let odf = RifeMetalFastInterpolator(model: .odfVFI)
    let packed422 = Packed422GPUConverter()
    private(set) var coreML: CoreMLRIFEEngine
    var selectionKey: String?

    init(inputKind: PlaybackInputKind) {
        self.inputKind = inputKind
        coreML = CoreMLRIFEEngine(inputKind: inputKind)
        settings = PlaybackSettings.forInput(inputKind)
    }

    func discardNativeHistory() {
        apple.discardPreviousFrame()
        vtFlow.discardPreviousFrame()
        metalFX.discardPreviousFrame()
        rifeMetal.discardPreviousFrame()
        odf.discardPreviousFrame()
    }

    func discardPairHistory() {
        fallback.reset()
        discardNativeHistory()
        coreML.reset()
        selectionKey = nil
    }

    /// Called only after this source's processing/worker queues have stopped.
    func close() {
        fallback.reset(); apple.reset(); vtFlow.reset(); metalFX.reset(); rifeMetal.reset(); odf.reset()
        packed422.reset(); coreML = CoreMLRIFEEngine(inputKind: inputKind); selectionKey = nil
    }

    func snapshot(for backend: InterpolationBackend)
        -> (frames: Int, status: String, processingSeconds: Double, active: Bool) {
        switch backend {
        case .rifeMetalFast: return rifeMetal.snapshot
        case .odfVFI: return odf.snapshot
        case .metalFX: return metalFX.snapshot
        case .vtOpticalFlow: return vtFlow.snapshot
        case .appleVideoToolbox, .rifeCoreML: return apple.snapshot
        }
    }
}
