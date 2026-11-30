//  PlaybackEngine.swift
//  MetalPlayer 重建工程 —— Phase 1 播放引擎主体
//
//  ┌─ 解封装线程 ── read packet ─┬─ 视频包队列(200) ── 视频解码线程 ── 帧队列(24) ── 渲染循环(主线程 vsync)
//  │                             └─ 音频包队列(600) ── 音频解码线程 ── 重采样 ── AVAudioPlayerNode
//  └─ 时钟：AVSyncClock（音频为主，墙钟回落）
//
//  三条并发规则，违反任何一条都会出难查的 bug：
//
//  1. **同一个 AVCodecContext，同一时刻只能有一个线程碰**。这不是洁癖：
//     FFmpeg 帧级线程内部有个 async 锁，`ff_thread_decode_frame()` 进入时释放、
//     返回前拿回；两个线程同时进去，第二个就会 `av_assert0` 直接中止进程：
//         Assertion fctx->async_lock failed at libavcodec/pthread_frame.c:178
//     靠 videoGate / audioGate 保证。视频与音频各自一把，解码仍然并行。
//     两者都会碰解码器的只有「流结束冲刷」和「seek」，都按门取→用→放。
//
//  2. **寻址（seek）是唯一需要「独占」的操作**。要动 AVFormatContext /
//     AVCodecContext / SwrContext，先 requestSeek()，由解封装线程执行
//     freezeAndWait() —— 冻住两把门、等在途任务退出，才动手。
//
//  3. **代际号（generation）作废陈旧数据**。seek 之后，此前已经从队列里取出的
//     包/帧都不再属于当前时间轴，靠代际号丢弃，而不是靠清空队列（清空有竞态窗口）。
//
//  关于 clock.scheduledAudioEnd / clock.hasAudio 这两个跨线程标量：
//  它们是 8 字节对齐的 Double/Bool，arm64 上对齐读写天然原子，刻意不加锁 ——
//  加锁会引入「时钟锁 → 锚点锁」的锁序反转（音频线程反向获取），得不偿失。

#if USE_FFMPEG

import Foundation
import CoreGraphics
import CoreVideo
import AVFoundation
import CFFmpeg

// MARK: - 状态

enum PlaybackState: Equatable {
    case idle
    case opening
    case playing
    case paused
    case ended
    case failed(String)

    var isActive: Bool { self == .playing }
}

protocol PlaybackEngineDelegate: AnyObject {
    func playbackEngine(_ engine: PlaybackEngine, didChange state: PlaybackState)
    func playbackEngine(_ engine: PlaybackEngine, didUpdateTime time: Double, duration: Double)
}

// MARK: - 引擎

final class PlaybackEngine {

    weak var delegate: PlaybackEngineDelegate?

    // MARK: 对外只读信息

    private(set) var url: URL?
    private var _networkQuality: NetworkMediaSession.QualityState?
    private var _danmakuSource: BilibiliDanmakuSource?
    var danmakuSource: BilibiliDanmakuSource? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _danmakuSource
    }

    var networkQuality: NetworkMediaSession.QualityState? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _networkQuality
    }

    private(set) var duration: Double = 0
    private(set) var videoSize: CGSize = .zero
    private(set) var sourceInfo: String = ""
    private(set) var isCaptureMode: Bool = false
    private var captureSession: AVCaptureSession?
    private var captureOutputDelegate: CaptureOutputDelegate?
    private var captureAudioPreviewOutput: AVCaptureAudioPreviewOutput?
    private struct CaptureInput {
        let frame: DecodedVideoFrame
        let contentFPS: Double
        let receivedHostTime: Double
    }
    private var captureInputWaitSamples: [Double] = [] // protected by frameLock
    private let captureFrameQueue = BoundedQueue<CaptureInput>(capacity: 2)
    private let captureProcessingQueue = DispatchQueue(label: "com.macrife.capture.processing", qos: .userInteractive)
    private let captureProcessingGroup = DispatchGroup()
    private var lastCaptureProcessedPTS: Double?
    private var console30Selector = Console30FrameSelector()
    private var captureRepeatedFramesSkipped = 0
    private var captureFPS: Double = 60.0
    private var captureContentFrameRate: Double = 60.0
    /// 面板请求的帧时长 / 帧率，留到 `startRunning()` 之后再落地（见 openCapture）。
    private var pendingCaptureFrameDuration: CMTime?
    private var pendingCaptureFPS: Double = 60.0

    /// 采集卡**实测**投递帧率（按主机时间窗内的实际回调计数）。
    ///
    /// 存在的理由：设备属性读回值可以是 60 而实际只出 20（驱动启动时重置），
    /// 只看配置值等于蒙眼开车。原版对应 `actualCaptureMismatch(threshold:)`
    /// 与 `logActualCaptureState(reason:)`。
    private var captureDeliveryRate = CaptureDeliveryRate()
    private var captureRateWarned = false
    /// 本次采集解析出的色彩信息，供面板显示与日志落盘。
    private var captureColorDescription = "—"
    private var capturePixelFormat: OSType?
    private var captureBufferSize = CGSize.zero
    private var latestCapturePTS: Double?
    private var latestCaptureHostTime: Double = 0
    // A single fresh SDR preview while the native interpolator prepares its first pair.
    // Both the callback and the render thread access it under frameLock.
    private var captureWarmupPreview: DecodedVideoFrame?
    private var waitingForFirstCapturePair = true
    private var captureDisplaySession: UInt64 = 0
    private var captureDisplay = CaptureDisplayMeasurements()
    private var captureLatencyTracker = CaptureLatencyTracker() // protected by frameLock
    var hasVideo: Bool { videoDecoder != nil || isCaptureMode }
    var hasAudio: Bool { audioOutput != nil || captureAudioPreviewOutput != nil }

    /// Phase 2：打开文件时取下的轨道快照（见 `open(url:)`）。主线程只读。
    /// 是个值类型数组，不是对 `MediaFileSource` 的活引用 —— 理由见 open 里的注释。
    private(set) var tracks: [TrackInfo] = []

    /// Phase 2 增补：开文件与切轨时取下的**详细参数快照**（Tab 监看面板的上半部分）。
    /// 与 `tracks` 同一套约定 —— 只读值类型，主线程随便读。
    private var _detail = MediaDetail()
    var detail: MediaDetail {
        stateLock.lock(); defer { stateLock.unlock() }
        return _detail
    }

    var audioTracks: [TrackInfo] { tracks.filter { $0.kind == .audio } }
    var videoTracks: [TrackInfo] { tracks.filter { $0.kind == .video } }
    var subtitleTracks: [TrackInfo] { tracks.filter { $0.kind == .subtitle } }

    /// 当前音轨的**流索引**。Phase 1 由 `av_find_best_stream` 在开文件时选定，之后不变。
    var currentAudioStreamIndex: Int? {
        guard let s = source, s.audioStreamIndex >= 0 else { return nil }
        return s.audioStreamIndex
    }

    /// 当前内封字幕轨的流索引。Phase 1 只挑一条；Phase 3 起可切。
    ///
    /// 读的是**快照**而不是 `source.subtitleStreamIndex` —— 后者归解封装线程所有
    ///（切轨会改它），主线程直接读就是跨线程摸同一个变量。
    /// 这个区别在 Phase 1 不明显（那时索引开文件后再不变），切轨之后就是真的了。
    var currentSubtitleStreamIndex: Int? {
        let index = selectedSubtitleStreamIndex
        return index >= 0 ? index : nil
    }

    /// 选中的字幕流索引（-1 = 关闭）。菜单用它回显勾选状态。
    var selectedSubtitleStreamIndex: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return _selectedSubtitleStreamIndex
    }

    /// 选中的音频流索引（-1 = 关闭）。菜单用它回显勾选状态。
    var selectedAudioStreamIndex: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return _selectedAudioStreamIndex
    }

    var currentTime: Double { clock.currentTime() }

    /// The timeline waits for the first video frame to anchor the clock after an open or seek.
    var timelineTime: Double? {
        stateLock.lock()
        let seeking = seekRequested != nil || isApplyingFileSeek
        let ended = _state == .ended
        stateLock.unlock()
        guard !seeking else { return nil }
        if ended, duration > 0 { return duration }
        if hasVideo {
            frameLock.lock()
            let anchored = loggedFirstFrame
            frameLock.unlock()
            guard anchored else { return nil }
        }
        return currentTime
    }

    var state: PlaybackState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state
    }

    var isPlaying: Bool { state == .playing }

    var volume: Float {
        get { audioOutput?.volume ?? captureAudioPreviewOutput?.volume ?? storedVolume }
        set {
            storedVolume = max(0, min(1, newValue))
            audioOutput?.volume = storedVolume
            captureAudioPreviewOutput?.volume = storedVolume
        }
    }

    // MARK: 内部状态

    private let stateLock = NSLock()
    private var _state: PlaybackState = .idle
    private var stopRequested = false
    private var isApplyingFileSeek = false
    private var seekRequested: Double?
    private var wantPlaying = false
    private var eofReached = false
    private var videoDrained = false
    private var audioDrained = false
    private var generation = 0
    private var minValidPTS: Double = 0

    private let anchorLock = NSLock()
    private var audioAnchorPTS: Double?
    private var audioTimeOffset: Double = 0
    private var audioBuffersScheduled = false

    private var storedVolume: Float = 1.0

    // MARK: 性能监看计数（Phase 2 增补）
    //
    // 只做单调递增的整数累加，不读时钟 —— FPS 由采样侧对时间求导（见 PlaybackStats.swift）。
    // 用一把独立的锁而不是复用 stateLock：这些计数器在三条线程上都会被写
    // （解码线程 +1、渲染线程 +1、主线程读），但它们和状态机没有不变式关系，
    // 分开锁可以避免把热路径塞进状态机的临界区。
    private let statsLock = NSLock()
    private var decodedVideoFrames = 0
    private var presentedFrames = 0
    private var droppedFrames = 0

    // MARK: 组件

    private var source: MediaFileSource?
    private var videoDecoder: VideoDecoder?
    private var audioDecoder: AudioDecoder?
    private var audioOutput: AudioOutput?

    // MARK: 字幕（Phase 3）
    //
    // 这里有两层线程关系，别混：
    //   · **libass 的那一层**（track / renderer 的内部状态）由 AssSubtitleRenderer
    //     自己的一把锁罩着 —— 解封装线程 feed、主线程 render，互斥在那边解决。
    //   · **这里这一层**只负责「替换引用」：切轨时解封装线程会把整个 renderer
    //     换成新实例，而主线程可能正在读那个属性。subtitleLock 就是为这一件事存在的，
    //     它**不会**被嵌套进 libass 那把锁（render 是拿到引用之后才调用的）。
    private let subtitleLock = NSLock()
    private var subtitleRendererStorage: SubtitleRenderable?
    private var subtitleSettings = SubtitleSettings.load()

    /// 字幕解码器。只属于解封装线程（与 MediaFileSource 同一套约定）。
    private var subtitleDecoder: SubtitleDecoder?

    /// 待处理的字幕请求：主线程写、解封装线程读。由 stateLock 保护。
    private var subtitleRequest: SubtitleRequest?

    /// 当前选中的字幕流索引快照（-1 = 关闭）。给主线程读（菜单勾选状态）。
    private var _selectedSubtitleStreamIndex = -1

    /// 待处理的音轨请求：主线程写、解封装线程读。由 stateLock 保护。
    private var audioTrackRequest: Int?
    /// 当前选中的音频流索引快照（-1 = 关闭）。给主线程读（菜单勾选状态）。
    private var _selectedAudioStreamIndex = -1

    enum SubtitleRequest {
        /// 切到某条内封轨。-1 = 关闭字幕（关字幕也是一种选择）。
        case internalTrack(Int)
        /// 加载外挂字幕文件。
        case externalFile(URL)
    }

    private let fileClock = AVSyncClock()
    private let captureClock = AVSyncClock()
    private var clock: AVSyncClock { isCaptureMode ? captureClock : fileClock }

    // MARK: 队列 / 线程

    private let videoPacketQueue = BoundedQueue<PacketItem>(capacity: 200)
    /// 音频包队列：**容量就是音频的读包预读量**，别开大。
    ///
    /// 踩过的坑：原本 600 包 ≈ 51 秒音频。解封装线程是唯一读文件的人，它按「哪个
    /// 队列先满就先卡在哪个」来限速 —— 音频队列能囤 51 秒，就永远轮不到视频队列
    /// 来卡它，结果音频一路囤到 600、解封装线程整条卡在音频队列上，视频包再也读
    /// 不出来（v=0）、画面冻死、补帧看门狗连跳。128 包 ≈ 10.9 秒，与视频侧 200 帧
    /// （≈8.3 秒）基本配平，谁先满都能及时把解封装线程刹住，不会互相饿死。
    private let audioPacketQueue = BoundedQueue<PacketItem>(capacity: 128)
    private let frameQueue = BoundedQueue<DecodedVideoFrame>(capacity: 240)
    private enum FileFrameItem {
        case frame(DecodedVideoFrame, generation: Int, fps: Double)
        case end(generation: Int)
    }
    private let fileInputQueue = BoundedQueue<FileFrameItem>(capacity: 4)
    private let fileProcessingQueue = DispatchQueue(label: "metalplayer.file.interpolation", qos: .userInitiated)
    private let fileProcessingGate = PipelineGate()
    // Protected by frameLock. Only the display thread changes the gate.
    private var fileBuffer = FilePlaybackBufferState()
    private var filePreview: DecodedVideoFrame? // frameLock; separate from timed playback
    private var previewOfferedGeneration: Int? // file processing thread
    private var lastPushedPTS: Double? = nil
    private let fileInterpolation = FrameInterpolationPipeline(inputKind: .videoFile)
    private let captureInterpolation = FrameInterpolationPipeline(inputKind: .captureCard)
    private var interpolationPipeline: FrameInterpolationPipeline {
        isCaptureMode ? captureInterpolation : fileInterpolation
    }
    private var pipelineSettings: PlaybackSettings { interpolationPipeline.settings }
    private var rifeEngine: RIFEInterpolationEngine { interpolationPipeline.fallback }
    private var appleInterpolator: AppleLowLatencyInterpolator { interpolationPipeline.apple }
    private var vtFlowInterpolator: VTOpticalFlowInterpolator { interpolationPipeline.vtFlow }
    private var metalFXInterpolator: MetalFXCaptureInterpolator { interpolationPipeline.metalFX }
    private var rifeMetalInterpolator: RifeMetalFastInterpolator { interpolationPipeline.rifeMetal }
    private var packed422Converter: Packed422GPUConverter { interpolationPipeline.packed422 }
    private var coreMLInterpolator: CoreMLRIFEEngine { interpolationPipeline.coreML }
    private var nativeInterpolationSelection: String? {
        get { interpolationPipeline.selectionKey }
        set { interpolationPipeline.selectionKey = newValue }
    }

    private func nativeInterpolationSnapshot(for backend: InterpolationBackend)
        -> (frames: Int, status: String, processingSeconds: Double, active: Bool) {
        interpolationPipeline.snapshot(for: backend)
    }
    /// 每个编解码上下文一把门闸：视频与音频独立，解码可以并行；
    /// 但同一把门闸保证「同一时刻只有一个线程在动这个 context」——
    /// FFmpeg 帧级线程的 async 锁不变式就靠它（详见 PipelinePrimitives.swift）。
    private let videoGate = PipelineGate()
    private let audioGate = PipelineGate()
    private let threadGroup = DispatchGroup()
    private let rifeGroup = DispatchGroup()
    private let openLock = NSLock()
    private let demuxQueue = DispatchQueue(label: "metalplayer.demux", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "metalplayer.video", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "metalplayer.audio", qos: .userInitiated)

    // MARK: 真·RIFE 异步推理管线（对齐原版 RIFE60 + MultiPairReorder 深流水线）
    //
    // 结构（四条线程，全部由 ensureRifePipeline 拉起、shutdownPipeline 关闭）：
    //   解码线程 → rifeInputQueue → 调度线程 rifeDispatchLoop
    //     · 把连续两帧组成帧对，计算插值时间戳（ticks），按 seq 提交；
    //     · 在途对数超软限 → 本对直通不插帧（protect interval）；
    //     · 超硬限 → 阻塞等待（背压传导回解码线程）。
    //   worker ×2–3（rifeWorkerLoop，按来源及档位启用模型实例）：
    //     · 各自从自己的作业队列取帧对，调 CoreMLRIFEEngine.runPair 并行推理
    //       （每 worker 独立 Engine 实例；微基准 .all 双 worker 聚合 44 对/s）；
    //     · 结果（含作为首元素的 f0）按 seq 推入重排缓冲。
    //   出口线程 rifeEmitLoop：
    //     · 按序从重排缓冲取结果推入 frameQueue —— 乱序完成、按序上屏。
    private enum RifeItem {
        case frame(DecodedVideoFrame, generation: Int, fps: Double)
        case end(generation: Int)
    }
    private struct RifeJob {
        let seq: Int
        let generation: Int
        let workerIndex: Int
        let f0: DecodedVideoFrame
        let f1: DecodedVideoFrame
        let ticks: [CoreMLRIFEEngine.RifeTick]
        let includeSourceFrame: Bool
        let fps: Double
        let settings: PlaybackSettings
    }
    private let rifeInputQueue = BoundedQueue<RifeItem>(capacity: 8)
    private var rifeJobQueues: [BoundedQueue<RifeJob>] = []
    private let rifeReorder = RifeReorderBuffer()
    private let rifeDispatchQueue = DispatchQueue(label: "metalplayer.rife60.dispatch", qos: .userInitiated)
    private let rifeEmitQueue = DispatchQueue(label: "metalplayer.rife60.emit", qos: .userInitiated)
    private let rifeWorkerQueues: [DispatchQueue] = [
        DispatchQueue(label: "metalplayer.rife60.worker0", qos: .userInitiated),
        DispatchQueue(label: "metalplayer.rife60.worker1", qos: .userInitiated),
        DispatchQueue(label: "metalplayer.rife60.worker2", qos: .userInitiated),
    ]
    /// 线程组是否已拉起（stateLock 保护；shutdownPipeline 复位）
    private var rifeThreadsStarted = false
    /// 在途帧对硬上限（超过则调度线程阻塞 —— 背压传导回解码）
    /// 旧值 6。实测 2x@30fps 下 GPU 争用（2 worker + 1 渲染）会让在途短暂冲到 3，
    /// 原软限 3 于是频繁误触发 protect-interval，把本可补的帧永久直通掉，输出被压到 ~48fps。
    /// 把硬限抬到 8、软限抬到 5，给瞬时抖动留余量：稳态在途仍远低于 5，
    /// 不会再误杀插值；真·worker 跟不上时也只是多缓冲几帧，不会退化成队列满死锁
    ///（队列满死锁的防线是下方 rifeAheadLimit，独立于本值）。
    private static let rifeMaxInflight = 12
    /// 在途帧对软上限（超过则本对直通不插帧 —— protect interval）
    private static let rifeSoftInflight = 8
    /// 端到端领先量上限（RIFE 输入 + 在途帧对×2 输出帧 + 帧队列）。
    /// 对齐原版 RIFE60_MAX_AHEAD 的职责：没有它，兜底引擎预热期会以解码
    /// 全速把 frameQueue 灌满，出口线程被满队列卡住 → 在途堆积 →
    /// protect interval 永久触发 → 插帧几乎全灭，且系统锁死在
    /// 「队列全满 + 纯直通」的病态平衡里（拖进度条清空队列后才短暂恢复）。
    ///
    /// 注意**不能**把 videoPacketQueue 计进来：解封装瞬间就能灌满 200 包，
    /// 而唯一能排空它的是解码线程自己 —— 一算它就是自锁死锁。
    /// 上限 48 = 帧队列(64) 之下的安全水位，出口线程永不被顶死。
    private static let rifeAheadLimit = 48
    /// 追帧直通计数（诊断用，调度线程独占写）
    private var rifeBehindFrames = 0
    /// 诊断：真推理 tick 计数（调度线程独占写）—— 判断每对实际跑了几个网络
    private var rifeChainTickCount = 0
    /// 诊断：调度分支快照（timeline 网格 / 定比）
    private var rifeLastBranch = "-"
    /// 诊断：最近一帧对的源帧率快照
    private var rifeLastFps: Double = 0

    /// 端到端领先量限流：补帧激活时由解码线程在入队前调用。
    /// 把解码领先显示的量压在 ~1s 内，管线常年半空，插帧才能按目标帧率流动。
    private func rifeThrottleWait(generation gen: Int) {
        while !isStopping {
            let ahead = rifeInputQueue.count
                      + 2 * rifeReorder.inflight + frameQueue.count
            if ahead <= fileBufferPolicy.capacity + 16 { return }
            if currentGeneration() != gen { return }
            stateLock.lock()
            let seekPending = (seekRequested != nil)
            stateLock.unlock()
            if seekPending { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    // MARK: 渲染侧（主线程独占）

    private let frameLock = NSLock()
    private var pendingFrame: DecodedVideoFrame?
    private var lastPresentedPTS: Double = -1
    private var loggedFirstFrame = false
    private var audioPrebufferDone = false
    private var captureTimestampMapper = CaptureTimestampMapper()
    private var captureClockStarted = false
    private var capturePlayoutClock = CapturePlayoutClock()

    private var captureLatencyPolicy: CaptureLatencyPolicy? {
        guard isCaptureMode else { return nil }
        let mode = pipelineSettings.captureLowLatencyMode
        return CaptureLatencyPolicy(isExtreme: mode == .extreme)
    }

    private var fileBufferPolicy: FilePlaybackBufferPolicy {
        let settings = fileInterpolation.settings
        let bytesPerPixel = detail.video?.pixelFormat.contains("10") == true ? 3 : 2
        return FilePlaybackBufferPolicy(targetFPS: settings.interpolationTargetFrameRate(source: interpolationSourceFPS),
            seconds: settings.fileBufferSeconds, memoryMB: settings.fileBufferMemoryMB,
            frameBytes: max(1, Int(videoSize.width) * Int(videoSize.height) * bytesPerPixel))
    }

    private var fileUsesInterpolation: Bool {
        guard !isCaptureMode, let decoder = videoDecoder else { return false }
        let settings = fileInterpolation.settings
        return FrameSourceContext.videoFile(fps: decoder.frameRate).needsInterpolation(
            enabled: settings.rifeRateMode != .off,
            targetFPS: settings.interpolationTargetFrameRate(source: decoder.frameRate))
    }

    private var fileAudioMayStart: Bool {
        stateLock.lock()
        let seeking = seekRequested != nil || isApplyingFileSeek || audioTrackRequest != nil
        stateLock.unlock()
        guard !seeking else { return false }
        guard fileUsesInterpolation else { return true }
        frameLock.lock(); defer { frameLock.unlock() }
        return !fileBuffer.isBuffering
    }

    /// Runs on the display thread. Buffering freezes both clocks without seeking
    /// or discarding completed AI frames; decoding/inference continue ahead.
    private func updateFileBuffering() -> Bool {
        let policy = fileBufferPolicy
        let drained = isVideoDrained && rifeInputQueue.isEmpty && rifeReorder.inflight == 0
        let mediaTime = clock.currentTime()
        frameLock.lock()
        let available = frameQueue.count + (pendingFrame == nil ? 0 : 1)
        let ranOut = available == 0 && loggedFirstFrame
            && mediaTime >= lastPresentedPTS + 1 / max(1, policy.targetFPS)
        let threshold = fileBuffer.initialThreshold(available: available, policy: policy, now: CACurrentMediaTime())
        let transition = fileBuffer.update(available: available, readyFrames: threshold,
                                          drained: drained, ranOut: ranOut)
        let ready = !fileBuffer.isBuffering
        let refills = fileBuffer.rebufferCount
        if ready { audioPrebufferDone = true }
        frameLock.unlock()
        if transition == .pause { FilePlaybackTrace.active?.record("refill", generation: currentGeneration()) }
        if transition == .play { FilePlaybackTrace.active?.record("ready", generation: currentGeneration(), value: Double(available)) }
        switch transition {
        case .wait, .pause:
            clock.pause()
            audioOutput?.pauseForBuffering()
            if transition == .pause { Self.log("视频缓存耗尽，暂停音画等待回填（第\(refills)次）") }
        case .play:
            if isWantPlaying {
                clock.start()
                anchorLock.lock(); let scheduled = audioBuffersScheduled; anchorLock.unlock()
                if scheduled { audioOutput?.play() }
                Self.log("视频缓存就绪：\(available)/\(policy.capacity)帧，恢复同步播放")
            }
        case .none: break
        }
        return ready
    }

    private var interpolationSourceFPS: Double {
        isCaptureMode ? captureContentFPS : (videoDecoder?.frameRate ?? detail.video?.frameRate ?? 24)
    }

    private var captureContentFPS: Double {
        stateLock.lock(); defer { stateLock.unlock() }
        return captureContentFrameRate
    }

    private var captureOutputCapacity: Int {
        guard let policy = captureLatencyPolicy else { return fileBufferPolicy.capacity }
        let settings = pipelineSettings
        let target = settings.interpolationTargetFrameRate(source: captureContentFPS)
        guard settings.rifeRateMode != .off,
              CaptureLatencyPolicy.requiresInterpolation(sourceFPS: captureContentFPS, targetFPS: target) else {
            return policy.passthroughCapacity
        }
        return policy.outputCapacity(sourceFPS: captureContentFPS, targetFPS: target)
    }

    private var ticker: Timer?
    private var audioStallWatchdogStart: TimeInterval = 0

    // dev-only：脚本化 seek 只触发一次（见 applyScriptedSeekIfRequested）。
    private var scriptedSeekDone = false

    // 仅 demux 线程读写（追踪用）
    private var demuxReadCount = 0
    private var pushTimeouts = 0
    private var lastDemuxTrace: TimeInterval = 0
    private var loggedEOF = false

    // dev-only：seek 之后要打印的前若干个包的计数
    private var postSeekPacketLog = 0

    // MARK: - 打开

    /// 打开媒体文件。会同步做完解封装/解码器初始化，并自动开始播放。
    /// 调用方应放在后台线程（内部有磁盘 I/O 与 FFmpeg 探测）。
    func open(url: URL, cancellation: NetworkMediaSession.Cancellation? = nil) throws {
        try open(url: url, quality: NetworkMediaSession.automatic, cancellation: cancellation, preparedSource: nil)
    }

    private func open(url: URL, quality: String, cancellation: NetworkMediaSession.Cancellation?,
                      preparedSource: MediaFileSource?) throws {
        openLock.lock()
        defer { openLock.unlock() }
        try cancellation?.check()
        shutdownPipeline()
        self.url = nil
        PlaybackSettings.shared.selectInput(.videoFile)

        stateLock.lock()
        stopRequested = false
        seekRequested = nil
        wantPlaying = true
        eofReached = false
        videoDrained = false
        audioDrained = false
        generation &+= 1
        minValidPTS = 0
        _state = .opening
        stateLock.unlock()
        // 复位队列（上一轮可能被 close 过）
        videoPacketQueue.reopen()
        audioPacketQueue.reopen()
        frameQueue.reopen()
        fileInputQueue.reopen()
        fileProcessingGate.unfreeze()
        captureFrameQueue.reopen()
        rifeInputQueue.reopen()
        rifeJobQueues.forEach { $0.reopen() }
        rifeReorder.reopen()
        videoGate.unfreeze()
        audioGate.unfreeze()
        frameLock.lock(); pendingFrame = nil; lastPresentedPTS = -1; loggedFirstFrame = false; audioPrebufferDone = false; frameLock.unlock()
        frameLock.lock(); filePreview = nil; fileBuffer = FilePlaybackBufferState(); frameLock.unlock()
        demuxReadCount = 0; pushTimeouts = 0; lastDemuxTrace = 0; loggedEOF = false
        anchorLock.lock(); audioAnchorPTS = nil; audioTimeOffset = 0; audioBuffersScheduled = false; anchorLock.unlock()
        // 性能计数归零：换文件之后旧的计数没有意义，留着会算出跨文件的假 FPS。
        resetStats()

        FilePlaybackTrace.active?.record("probeStart")
        let src = try preparedSource ?? MediaFileSource.open(url: url, quality: quality, cancellation: cancellation)
        try cancellation?.check()
        FilePlaybackTrace.active?.record("probeEnd")
        self.url = url
        self.source = src
        self.duration = src.duration
        self.minValidPTS = 0

        // Phase 2：轨道清单在开文件时**取一次快照**，之后 UI 只读这份数组。
        //
        // 为什么不提供「随时去问 MediaFileSource」的口子：那个类有明确的线程约定
        // （只允许解封装线程碰，见文件头）。菜单是主线程构造的，越界读
        // AVFormatContext 等于在两个线程上同时摸一个结构体 —— 正是 Phase 1
        // 那个 async_lock 断言的同类问题。快照没有这个问题：它是个值类型数组。
        //
        // 轨道在播放期间不会变（换轨只切解码器，不增删流），所以一次快照足够。
        self.tracks = src.enumerateTracks()
        // 同上：详细参数也在这里取一次快照（Tab 监看面板的上半部分）。
        // 之后若做切轨/改参数，这份快照要跟着更新 —— 目前没有那些路径。
        stateLock.lock()
        self._detail = src.detail()
        self._networkQuality = src.networkQuality
        self._danmakuSource = src.danmakuSource
        stateLock.unlock()

        // Phase 3：字幕管线。必须在这里建 —— 此刻解封装线程还没起来（startThreads 在后面），
        // 而 `codecParameters` / `embeddedFonts` 都归解封装线程所有。
        setupSubtitlePipeline(source: src)

        sourceInfo = "\(src.formatName) · \(FFmpegSupport.timeLabel(src.duration))"
            + (src.hasVideo ? " · " + src.videoSummary() : "")
            + (src.hasAudio ? " · " + src.audioSummary() : "")

        if src.hasVideo, let par = src.codecParameters(at: src.videoStreamIndex) {
            let useHW = (pipelineSettings.decodeMode == .hardware)
            let dec = try VideoDecoder(parameters: par,
                                       timeBase: src.videoTimeBase,
                                       useHardware: useHW,
                                       frameRate: src.videoFrameRate,
                                       isMTSOrInterlacedHint: src.isMTSOrInterlacedHint,
                                       rebuildTimeline: src.videoTimestampsAreDecodeOrder)
            videoDecoder = dec
            videoSize = CGSize(width: dec.width, height: dec.height)
            Self.log("视频解码器已建立: \(dec.codecName) (\(dec.isHardwareAccelerated ? "硬解 VideoToolbox" : "软解")) [MTS/隔行提示: \(src.isMTSOrInterlacedHint), 时间轴重建: \(dec.rebuildTimeline)]")
        }
        let initialAudioIdx = src.audioStreamIndex
        stateLock.lock(); _selectedAudioStreamIndex = initialAudioIdx; stateLock.unlock()

        if src.hasAudio, let par = src.codecParameters(at: src.audioStreamIndex) {
            if let dec = try? AudioDecoder(parameters: par, timeBase: src.audioTimeBase) {
                audioDecoder = dec
                let out = AudioOutput(sampleRate: 48_000, channels: 2)
                out.volume = storedVolume
                out.onConfigurationChange = { [weak self] in
                    self?.handleAudioConfigurationChange()
                }
                do {
                    try out.start()
                    audioOutput = out
                    Self.log("音频输出已启动: \(out.format.sampleRate)Hz / \(out.format.channelCount)ch")
                } catch {
                    // 没有可用输出设备：退化成「有音轨但不播」，时钟改走墙上时间
                    audioOutput = nil
                    audioDecoder = nil
                    Self.log("音频输出启动失败，改走墙上时钟: \(error.localizedDescription)")
                }
            }
        }

        clock.hasAudio = (audioOutput != nil)
        clock.scheduledAudioEnd = 0
        clock.reset(to: 0)
        anchorLock.lock()
        audioTimeOffset = 0
        anchorLock.unlock()
        clock.audioTimeProvider = { [weak self] () -> Double? in
            guard let self,
                  let out = self.audioOutput,
                  let played = out.renderedSeconds() else { return nil }
            self.anchorLock.lock()
            let anchor = self.audioAnchorPTS
            let offset = self.audioTimeOffset
            self.anchorLock.unlock()
            guard let a = anchor else { return nil }
            return max(0, a + played - offset)
        }

        startThreads()
        startTicker()
        Self.log("已打开 \(url.lastPathComponent) — \(sourceInfo)")

        // 自动开播：等价于原版「打开即播」的行为
        clock.start()
        setState(.playing)
    }

    // MARK: - 播放控制

    func play() {
        // 放完之后再点播放 = 从头重播。
        //
        // 这里原来是 `seek(to: 0); return` —— 只丢一个 seek 请求就退出，
        // 状态机仍停在 .ended、wantPlaying 仍是 false、时钟仍是暂停的。
        // 于是这条分支成了死路：再点一次还是 .ended，还是只 seek(0)，
        // 永远起不来（用户报的就是「不能点击播放再放一次」）。
        // 必须走完下面那整套起播动作，只是把位置先归零。
        if state == .ended {
            restartFromBeginning()
            return
        }
        stateLock.lock(); wantPlaying = true; stateLock.unlock()
        anchorLock.lock(); let scheduled = audioBuffersScheduled; anchorLock.unlock()
        let rifeActive = isCaptureMode && pipelineSettings.rifeRateMode != .off
        // 补帧模式下：必须等待首批插值帧预缓冲就绪才唤醒音频，彻底防止音频抢跑导致的画面追赶与疯狂丢帧
        if scheduled && (!rifeActive || audioPrebufferDone) && fileAudioMayStart {
            if Self.pauseDiagEnabled {
                Self.log("[play] 唤醒音频：scheduled=true rife=\(rifeActive) prebuffer=\(audioPrebufferDone)")
            }
            audioOutput?.play()
        } else if Self.pauseDiagEnabled {
            Self.log("[play] 跳过唤醒：scheduled=\(scheduled) rife=\(rifeActive) "
                     + "prebuffer=\(audioPrebufferDone) "
                     + String(format: "限流超前 %.2fs | ", clock.scheduledLead())
                     + (audioOutput?.debugStateText ?? "无"))
        }
        clock.start()
        setState(.playing)
    }

    /// 结束态的「从头再来」：先把播放意图立起来，再下 seek 请求，最后推状态。
    ///
    /// 顺序不能反：`applySeek` 末尾读 `wantPlaying` 决定要不要让音频继续，
    /// 而 seek 是**异步**的（由解封装线程执行），这里若先改状态后下请求，
    /// applySeek 就可能读到旧的 false 把音频按回去。
    private func restartFromBeginning() {
        stateLock.lock(); wantPlaying = true; stateLock.unlock()
        seek(to: 0)

        // 时钟立刻归零并起走：进度条不再钉在片尾。
        // 真正的精确对齐由首帧上屏时那次 `clock.reset(to: 首帧 pts)` 兜底
        //（applySeek 已把 loggedFirstFrame 复位，所以那次对齐一定会发生）。
        clock.reset(to: 0)
        clock.start()

        // 这里**不能**直接 audioOutput?.play()：seek 会 flush 掉旧 buffer，
        // 空 buffer 起播时 playerTime 会空转把时钟带飞（applySeek 注释里那次
        // throttleAudio 死锁就是这么来的）。交给音频线程排入第一个 buffer
        // 后自行触发（见 audioLoop 里的 `if isWantPlaying, !out.isPlaying`）。
        setState(.playing)
        Self.log("从头重播：结束态 → 播放")
    }

    func pause() {
        stateLock.lock(); wantPlaying = false; stateLock.unlock()
        audioOutput?.pause()
        clock.pause()
        // 这里**不能**清 audioPrebufferDone。
        //
        // 它的语义是「首批插值帧已经缓冲够，可以把音频放出来了」，属于**本次起播**
        // 的一次性前置条件（open / seek 时归零）。暂停恢复时帧队列里早就有几十帧，
        // 没有任何理由重新等一次预缓冲；清了它只会让 `play()` 里的
        // `scheduled && (!rifeActive || audioPrebufferDone)` 判定为假，
        // 而唯一能把它重新置 true 的 pushOutputs 恰好要求解码线程继续出帧——
        // 暂停时队列是满的、出不了帧，于是恢复时没人唤醒音频，
        // renderedSeconds() 恒为 nil、音频主时钟冻结在暂停那一刻，画面与进度条一起停死。
        setState(.paused)
    }

    func togglePlayPause() {
        if state == .playing { pause() } else { play() }
    }

    private func handleAudioConfigurationChange() {
        Self.log("音频硬件配置改变（设备休眠唤醒或输出切换），重新校准音视频时间轴...")
        anchorLock.lock()
        audioAnchorPTS = nil
        audioTimeOffset = 0
        audioBuffersScheduled = false
        anchorLock.unlock()
        clock.scheduledAudioEnd = currentTime
    }

    func seek(to seconds: Double) {
        FilePlaybackTrace.active?.record("seek", pts: seconds)
        let clamped = max(0, min(seconds, duration > 0 ? duration : seconds))
        stateLock.lock()
        seekRequested = clamped
        eofReached = false
        stateLock.unlock()

        // 放完之后拖进度条：必须把状态机从 .ended 拉回 .paused。
        // 否则状态一直挂在 .ended，play() 每次都走「只 seek(0)」那条死路，
        // 而时钟还停在片尾那一格不动 —— 进度条看着就是「拉不动」。
        if state == .ended {
            // 时钟是暂停的，reset 之后 currentTime 立刻等于目标点，
            // 渲染下一次取帧就能把目标位置的画面顶上来。
            clock.reset(to: clamped)
            setState(.paused)
            Self.log(String(format: "结束态拖动进度条 → %.2fs（已复活为暂停态）", clamped))
        }
    }

    /// 彻底停止并释放资源。会等待所有工作线程退出。
    func shutdown() {
        openLock.lock()
        defer { openLock.unlock() }
        shutdownPipeline()
        url = nil
        setState(.idle)
    }

    // MARK: - 热切换（Phase 2 增补）

    /// 就地重建管线：不重启 APP，把正在放的这个文件按**当前设置**从头拉起一遍，
    /// 保留播放位置与播放/暂停状态。
    ///
    /// 为什么需要它：原版对 RIFE 模型 / 档位 / 核心数这类设置的做法是
    /// 「保存 + 提示下次重启播放器后生效」（文案 `restart_next_launch_with_mode`）。
    /// 那些设置影响的正是**管线本身**（解码器 / 推理引擎 / 渲染链），
    /// 而管线是开文件时按当时设置搭起来的 —— 所以原版只能重启。
    /// 本工程改成：设置一变就把管线拆了重建，用户不必重启。
    ///
    /// 调用方：`PlayerContainerView` 收到 `.playbackSettingsDidChange` 且判定
    /// 「这项影响管线」时。内部会重入 `open(url:)`，那是个重活（磁盘 I/O），
    /// 所以调用方应保证在后台线程；这里不做线程跳转，避免和调用方的调度打架。
    ///
    /// - Returns: 是否真的重建了（没文件可重开时返回 false，调用方据此决定要不要提示）。
    @discardableResult
    func reloadInPlace(cancellation: NetworkMediaSession.Cancellation? = nil,
                       quality: String? = nil) throws -> Bool {
        guard cancellation?.isCancelled != true, let target = url else { return false }
        let requested = quality ?? networkQuality?.requested ?? NetworkMediaSession.automatic
        // Resolve and open the new network source before closing the old one.
        let prepared = target.isFileURL ? nil : try MediaFileSource.open(
            url: target, quality: requested, cancellation: cancellation)
        let position = timelineTime ?? currentTime
        let resumeAt = duration > 0 ? min(max(0, position), duration) : (target.isFileURL ? position : 0)
        let wasPlaying = isPlaying

        try open(url: target, quality: requested, cancellation: cancellation, preparedSource: prepared)
        if resumeAt > 0.05 { seek(to: resumeAt) }
        if !wasPlaying { pause() }
        Self.log("热切换：已就地重建管线 — \(target.lastPathComponent)"
                 + String(format: " · 续播 %.2fs · %@", resumeAt, wasPlaying ? "保持播放" : "保持暂停"))
        return true
    }

    // MARK: - 渲染取帧（主线程调用）

    /// 返回「此刻该显示」的帧；没有就返回 nil（渲染器继续显示上一帧）。
    ///
    /// 顺带记三个性能计数（丢帧 / 上屏帧）。**刻意在释放 `frameLock` 之后**再更新
    /// 那组计数器 —— 两把锁嵌套就得分清「谁在外面」，而这里没有任何理由嵌套：
    /// 计数在临界区外做，锁序永远只有单层的 frameLock 或单层的 statsLock。
    var traceAudioTime: Double? { clock.rawAudioTime() }

    func nextFrameForDisplay() -> DecodedVideoFrame? {
        guard !isCaptureMode || isPlaying else { return nil }
        let displayGen: Int
        if isCaptureMode {
            displayGen = 0
        } else {
            stateLock.lock()
            let seeking = seekRequested != nil || audioTrackRequest != nil || isApplyingFileSeek || stopRequested
            displayGen = generation
            stateLock.unlock()
            guard !seeking else { return nil }
            if fileUsesInterpolation {
                let waiting: Bool
                if isWantPlaying {
                    waiting = !updateFileBuffering()
                } else {
                    frameLock.lock(); waiting = fileBuffer.isBuffering; frameLock.unlock()
                }
                if waiting {
                    frameLock.lock()
                    let preview = filePreview
                    filePreview = nil
                    frameLock.unlock()
                    guard let preview, preview.playbackGeneration == displayGen else { return nil }
                    FilePlaybackTrace.active?.record("preview", generation: displayGen, pts: preview.pts)
                    return preview
                }
            }
        }
        let now = clock.currentTime()

        var lateDropped = 0
        var presented: DecodedVideoFrame?

        let settings = pipelineSettings
        let sourceFPS = interpolationSourceFPS
        let targetFPS = settings.interpolationTargetFrameRate(source: sourceFPS)
        let isInterpolating = settings.rifeRateMode != .off
            && CaptureLatencyPolicy.requiresInterpolation(sourceFPS: sourceFPS, targetFPS: targetFPS)

        frameLock.lock()
        if isCaptureMode {
            // 目标网格端点与下一对的源帧可能只差微秒，不能当成两张独立画面。
            let minimumStep = isInterpolating ? 0.25 / max(1, targetFPS) : 0
            if let preview = captureWarmupPreview {
                captureWarmupPreview = nil
                if preview.pts > (pendingFrame?.pts ?? lastPresentedPTS) { pendingFrame = preview }
            }
            if pendingFrame == nil { pendingFrame = frameQueue.tryPop() }
            while let candidate = pendingFrame, candidate.pts <= lastPresentedPTS + minimumStep {
                pendingFrame = frameQueue.tryPop()
                lateDropped += 1
            }
            if let first = pendingFrame {
                let interval = 1.0 / max(1, targetFPS)
                let newestPTS = max(first.pts, frameQueue.peekLast()?.pts ?? first.pts)
                let hostTime = CACurrentMediaTime()
                let selectedBackend = settings.interpolationBackend
                let nativeDue: Double?
                if isInterpolating, selectedBackend != .rifeCoreML, let latestCapturePTS {
                    let timing = nativeInterpolationSnapshot(for: selectedBackend)
                    nativeDue = timing.active && timing.frames > 0 ? CapturePlayoutClock.livePresentationTime(
                        latestPTS: latestCapturePTS, receivedHostTime: latestCaptureHostTime, hostTime: hostTime,
                        sourceFPS: sourceFPS, processingSeconds: timing.processingSeconds) : nil
                } else {
                    nativeDue = nil
                }
                let due: Double
                if let nativeDue {
                    due = nativeDue
                } else if isInterpolating && !(waitingForFirstCapturePair && selectedBackend != .rifeCoreML) {
                    due = capturePlayoutClock.presentationTime(hostTime: hostTime,
                        nextPTS: first.pts, newestPTS: newestPTS, frameInterval: interval,
                        sourceInterval: 1.0 / max(1, sourceFPS), isInterpolated: first.isInterpolated)
                } else {
                    due = newestPTS
                }
                while let candidate = pendingFrame, !isInterpolating || CapturePlayoutClock.isReady(
                    pts: candidate.pts, due: due, interval: interval, midpoint: candidate.isInterpolated,
                    alreadySelected: presented != nil, nativePair: nativeDue != nil) {
                    if candidate.pts > (presented?.pts ?? lastPresentedPTS) + minimumStep {
                        if presented != nil { lateDropped += 1 }
                        presented = candidate
                    } else {
                        lateDropped += 1
                    }
                    pendingFrame = frameQueue.tryPop()
                }
                if let frame = presented {
                    lastPresentedPTS = frame.pts
                    if !loggedFirstFrame {
                        loggedFirstFrame = true
                        Self.log("首帧上屏 pts=\(String(format: "%.3f", frame.pts))s [采集低延迟 · AI补帧=\(isInterpolating)]")
                    }
                }
            }
        } else {
            // 严格过滤并丢弃任何小于当前有效起始 PTS 或小于已呈现 PTS 的旧世代过期残留帧（seek/起播残留/逆序帧）
            let validFloor = max(currentMinValidPTS, loggedFirstFrame ? lastPresentedPTS : 0)
            filePreview = nil
            if pendingFrame == nil { pendingFrame = frameQueue.tryPop() }
            while let candidate = pendingFrame,
                  candidate.playbackGeneration != displayGen || candidate.pts < validFloor {
                pendingFrame = frameQueue.tryPop()
                lateDropped += 1
            }

            // 迟到丢帧保护门限与音画脱节自愈：
            // 1. 若时钟超前画面过多（> desyncThreshold），说明发生了暂停恢复、瞬时卡顿或音频漂移。
            //    此时若继续单向丢帧，会导致解码/补帧赶不上时钟进而陷入死循环丢帧卡死（画面冻结、进度条照走）。
            //    因此直接将主时钟拉回到当前有效画面的 PTS，重置音频基准，彻底消除卡死。
            // 2. 若时钟滞后于画面过多（candidate.pts > now + 0.25），说明时钟被异常回拨或落后。
            //    立即拉齐时钟至当前画面，避免画面定格等待时钟爬升。
            // 3. 正常小幅落后（音频领先在 lateThreshold 内）：通过丢弃过期帧追赶时钟，保证音画严格同步。
            let lateThreshold = isInterpolating ? 0.35 : 0.15
            let desyncThreshold = isInterpolating ? 0.60 : 0.35

            if loggedFirstFrame, let candidate = pendingFrame {
                let diff = now - candidate.pts
                if diff > desyncThreshold && candidate.pts >= lastPresentedPTS {
                    clock.reset(to: candidate.pts)
                    anchorLock.lock()
                    if let a = audioAnchorPTS {
                        let played = audioOutput?.renderedSeconds() ?? 0.0
                        self.audioTimeOffset = (a + played) - candidate.pts
                    }
                    anchorLock.unlock()
                } else if diff < -0.25 && candidate.pts >= lastPresentedPTS {
                    clock.reset(to: candidate.pts)
                    anchorLock.lock()
                    if let a = audioAnchorPTS {
                        let played = audioOutput?.renderedSeconds() ?? 0.0
                        self.audioTimeOffset = (a + played) - candidate.pts
                    }
                    anchorLock.unlock()
                } else if diff > lateThreshold {
                    while let c = pendingFrame, now - c.pts > lateThreshold {
                        pendingFrame = frameQueue.tryPop()
                        lateDropped += 1
                    }
                }
            }

            // 提前上屏容差：按源帧率覆盖 ~70% 的刷新周期（24fps → 22ms，60fps → 11ms）。
            // 音频主时钟是采样计数驱动的，但 `lastRenderTime` 只在渲染周期边界更新，
            // 折算下来有 10~21ms 的台阶。容差必须盖住这个台阶，否则本该这拍上屏的帧
            // 会一直等到下一拍，表现为周期性抽动。写死 8ms 时 24fps 片源正好卡在台阶边缘。
            let srcFPS = videoDecoder?.frameRate ?? (isCaptureMode ? captureFPS : 24.0)
            let targetFPS = pipelineSettings.interpolationTargetFrameRate(source: srcFPS)
            let activeFPS = targetFPS > 0 ? targetFPS : (srcFPS > 0 ? srcFPS : 60.0)
            let earlyTolerance = max(0.010, min(0.022, 0.70 / activeFPS))
            let effectiveNow = clock.currentTime()

            if let candidate = pendingFrame {
                // 首帧必须无条件上屏并重锚时钟。
                //
                // 起播 + 恢复进度（open → seek 到上次位置）存在竞态：音频可能先排入
                // seek 之前的缓冲又被打断，时钟可能冻在 target、而首批解码出的帧 pts
                // 略微超前于冻结值。此时 `candidate.pts <= now + tol` **永远不成立**
                // —— 画面不出 → 帧队列灌满 → demux 阻塞 → 音频断供 → 时钟更动不了，
                // 整条管线死锁；而下面两处「时钟拉齐」自愈都被 `loggedFirstFrame`
                // 门住，首帧恰恰进不去。实测表现：上屏 0 帧、时钟停滞 → 墙钟回落到
                // 错误锚点，进度条疯走（即「音画不同步」的一条实锤路径）。
                // 首帧本来就是时钟基准（见下面 reset(to:)），直接上屏即可。
                let isFirstFrame = !loggedFirstFrame
                if candidate.pts <= effectiveNow + earlyTolerance || isFirstFrame {
                    pendingFrame = nil
                    let prevPTS = lastPresentedPTS
                    lastPresentedPTS = candidate.pts
                    if loggedFirstFrame, candidate.pts < prevPTS {
                        Self.log("🚨🚨🚨 BACKWARD PTS DETECTED in nextFrameForDisplay! prev=\(prevPTS) cur=\(candidate.pts) diff=\(candidate.pts - prevPTS)")
                    }
                    if !loggedFirstFrame {
                        loggedFirstFrame = true
                        anchorLock.lock()
                        if let a = audioAnchorPTS {
                            let played = audioOutput?.renderedSeconds() ?? 0.0
                            self.audioTimeOffset = (a + played) - candidate.pts
                        }
                        anchorLock.unlock()
                        clock.reset(to: candidate.pts)
                        Self.log("首帧上屏 pts=\(String(format: "%.3f", candidate.pts))s (音视频时钟基准已绝对对齐)")
                    }
                    presented = candidate
                }
            }
        }
        if isCaptureMode, let frame = presented {
            captureLatencyTracker.select(pts: frame.pts, hostTime: CACurrentMediaTime())
            if let latestCapturePTS {
                presented?.captureDisplayStamp = (latestCaptureHostTime + (frame.pts - latestCapturePTS), captureDisplaySession)
            }
        }
        frameLock.unlock()

        if lateDropped > 0 { noteDroppedFrame(count: lateDropped) }
        guard let frame = presented else { return nil }
        notePresentedFrame()
        // dev-only：MP_DUMP_FRAME 指定时导出符合目标 pts 的第一帧（见 FrameDumper）
        FrameDumper.dumpIfRequested(frame)
        return frame
    }

    func recordCapturePresentation(origin: Double, session: UInt64, interpolated: Bool, time: Double) {
        frameLock.lock(); defer { frameLock.unlock() }
        guard session == captureDisplaySession else { return }
        captureDisplay.record(origin: origin, interpolated: interpolated, time: time)
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("[PlaybackEngine] \(message)\n".utf8))
    }

    // MARK: - 线程启动 / 收尾

    private func startThreads() {
        // 只要文件里有音轨就把音频解码线程拉起来 —— 即便解码器没能建起来
        // （例如没有可用输出设备），也需要有人把音频包队列排空，
        // 否则解封装线程会在这条队列上阻塞，连视频一起卡死。
        let shouldDrainAudio = (source?.hasAudio ?? false)

        threadGroup.enter()
        fileProcessingQueue.async { [weak self] in
            defer { self?.threadGroup.leave() }
            self?.fileProcessingLoop()
        }

        threadGroup.enter()
        demuxQueue.async { [weak self] in
            defer { self?.threadGroup.leave() }
            self?.demuxLoop()
        }

        threadGroup.enter()
        videoQueue.async { [weak self] in
            defer { self?.threadGroup.leave() }
            self?.videoLoop()
        }

        if shouldDrainAudio {
            threadGroup.enter()
            audioQueue.async { [weak self] in
                defer { self?.threadGroup.leave() }
                self?.audioLoop()
            }
        }
    }

    private func shutdownPipeline() {
        stopTicker()

        stateLock.lock()
        stopRequested = true
        seekRequested = nil
        wantPlaying = false
        generation &+= 1
        stateLock.unlock()

        source?.interruptNetworkIO()
        clock.pause()
        frameLock.lock(); filePreview = nil; frameLock.unlock()
        captureSession?.stopRunning()
        captureSession = nil
        captureOutputDelegate = nil
        captureFrameQueue.close()
        captureFrameQueue.flush()

        // 唤醒所有门闸；共享引擎缓存在线程退出后再重置。
        videoGate.cancel()
        audioGate.cancel()
        fileProcessingGate.cancel()

        // 冲刷并关闭队列唤醒所有阻塞中的线程
        rifeReorder.discardPending()
        rifeReorder.close()
        videoPacketQueue.flush()
        videoPacketQueue.close()
        audioPacketQueue.flush()
        audioPacketQueue.close()
        frameQueue.flush()
        frameQueue.close()
        fileInputQueue.flush()
        fileInputQueue.close()
        rifeInputQueue.flush()
        rifeInputQueue.close()
        rifeJobQueues.forEach {
            $0.flush()
            $0.close()
        }
        stateLock.lock(); rifeThreadsStarted = false; stateLock.unlock()

        // close 已唤醒采集处理线程；不能让上一会话的转换/兜底插帧跨进下一会话。
        captureProcessingGroup.wait()
        frameLock.lock()
        captureWarmupPreview = nil
        captureDisplaySession &+= 1
        frameLock.unlock()

        // 显式等待 RIFE 异步推理管线所有调度/工作/出口线程彻底退出
        if rifeGroup.wait(timeout: .now() + 1.0) == .timedOut {
            FileHandle.standardError.write(
                Data("[PlaybackEngine] 警告：RIFE管线线程未在 1s 内退出\n".utf8))
        }

        // 等线程真正退出（每个线程都在 threadGroup 里）
        if threadGroup.wait(timeout: .now() + 1.0) == .timedOut {
            FileHandle.standardError.write(
                Data("[PlaybackEngine] 警告：工作线程未在 1s 内退出\n".utf8))
            if let source, !source.url.isFileURL { threadGroup.wait() }
        }

        interpolationPipeline.close()
        // 此时工作线程均已退出，安全关闭音频输出
        audioOutput?.teardown()

        // 此时没有线程在跑，可以安全拆组件
        captureAudioPreviewOutput = nil
        isCaptureMode = false
        source?.close()
        source = nil
        videoDecoder = nil
        audioDecoder = nil
        audioOutput = nil
        subtitleDecoder?.close()
        subtitleDecoder = nil
        subtitleRenderer = nil
        stateLock.lock()
        _selectedSubtitleStreamIndex = -1
        subtitleRequest = nil
        _selectedAudioStreamIndex = -1
        audioTrackRequest = nil
        stateLock.unlock()
        setExternalSubtitleName(nil)
        tracks = []
        stateLock.lock()
        _detail = MediaDetail()
        _networkQuality = nil
        _danmakuSource = nil
        stateLock.unlock()
        resetStats()
        clock.audioTimeProvider = nil
        anchorLock.lock(); audioAnchorPTS = nil; audioTimeOffset = 0; audioBuffersScheduled = false; anchorLock.unlock()
    }

    // MARK: - 解封装线程

    private func demuxLoop() {
        while !isStopping {
            if let target = takeSeekRequest() {
                applySeek(target)
                continue
            }
            // 音轨请求（切音轨）由这个线程执行
            if let req = takeAudioTrackRequest() {
                applyAudioTrackRequest(req)
                continue
            }
            // 字幕请求（切轨 / 装外挂）由这个线程执行 —— 它要动 MediaFileSource
            // 的流索引、重建字幕解码器，两件事都归这个线程所有。
            if let req = takeSubtitleRequest() {
                applySubtitleRequest(req)
                continue
            }
            if isEOF {
                Thread.sleep(forTimeInterval: 0.05)   // 等可能的 seek
                continue
            }
            guard let src = source else { return }

            let gen = currentGeneration()
            // 本循环永不返回（`continue` 一路绕回去），autorelease 临时对象
            // 会永久堆积。每趟读包 + 拷贝都包一层池排掉 —— 与 video/worker/
            // emit 三个循环同一个道理（那三个是泄漏到 1.3GB/s 的元凶）。
            // 池必须是闭包，而 `continue` 穿不过去，所以把整段搬进
            // demuxStep（里面的 continue 变成 return）。
            autoreleasepool { demuxStep(src: src, gen: gen) }
        }
    }

    /// demuxLoop 的单趟主体。抽出来是为了能整段包进 autoreleasepool：
    /// 原地的 `continue` 在这里写成 `return`，语义一致（都表示「本趟结束」）。
    private func demuxStep(src: MediaFileSource, gen: Int) {
        // 读包不需要门闸：AVFormatContext 只有解封装线程会碰
        //（seek 也是由这个线程执行的），本身就没有并发。
        let read = src.readNextPacket()

        if Self.traceEnabled {
            let now = Date.timeIntervalSinceReferenceDate
            if now - lastDemuxTrace > 0.5 {
                lastDemuxTrace = now
                Self.log("demux: 累计读包 \(demuxReadCount) | 队列 v=\(videoPacketQueue.count) "
                         + "a=\(audioPacketQueue.count) | 推送超时 \(pushTimeouts) | EOF=\(isEOF)")
            }
        }

        if read == nil {
            guard !isStopping else { return }
            if let failure = src.networkReadFailure {
                stateLock.lock()
                eofReached = true
                wantPlaying = false
                stateLock.unlock()
                audioOutput?.pause()
                clock.pause()
                setState(.failed(MPText.t("网络读取中断。\(failure.localizedDescription)",
                                          "Network read interrupted. \(failure.localizedDescription)")))
                return
            }
            if !loggedEOF {
                loggedEOF = true
                Self.log("demux: av_read_frame 返回文件尾（累计读包 \(demuxReadCount)）")
            }
            signalEndOfStream(generation: gen)
            return
        }
        demuxReadCount += 1

        var kind: PacketKind?
        var box: PacketBox?
        if let r = read {
            // 字幕包：**不入队、不开线程**，就在解封装线程原地处理完。
            //
            // 为什么不为它建第三条队列 + 第三个线程：字幕包是低频的（几秒一个），
            // 处理也只是「解析一行文本 + 往 libass 的 track 里加一条」，
            // 换来的并发度抵不上多一套队列 / 代际 / 收尾逻辑的复杂度。
            //
            // 代际检查不能省：seek 之前读到的字幕属于旧时间轴。
            // 喂进去虽不至于显示错（libass 是按时间查的），但会白占内存。
            if r.index == src.subtitleStreamIndex && src.subtitleStreamIndex >= 0 {
                if currentGeneration() == gen {
                    ingestSubtitlePacket(r.packet, source: src)
                }
                return
            }
            if r.index == src.videoStreamIndex { kind = .video }
            else if r.index == src.audioStreamIndex { kind = .audio }
            if kind != nil {
                box = PacketBox(copying: r.packet)
                if let trace = FilePlaybackTrace.active, r.index == src.videoStreamIndex {
                    trace.record("videoPacket", generation: gen, sequence: Int(r.packet.pointee.pos))
                }
                // dev-only：seek 之后打印前若干个包的流号与 pts，确认解封装器落在哪个时间段。
                if Self.traceEnabled, postSeekPacketLog > 0, let k = kind {
                    postSeekPacketLog -= 1
                    let tb = (k == .video) ? src.videoTimeBase : src.audioTimeBase
                    let rawTS = r.packet.pointee.pts != Int64.min
                        ? r.packet.pointee.pts : r.packet.pointee.dts
                    let secs = rawTS == Int64.min ? Double.nan
                                                 : FFmpegSupport.seconds(rawTS, tb)
                    Self.log(String(format: "demux[seek后]: %@ 包 pts=%.3fs (raw %lld)",
                                    k == .video ? "视频" : "音频", secs, rawTS))
                }
            }
        }

        guard let k = kind, let b = box else { return }
        // 已经 seek 过了：这个包属于旧时间轴
        if currentGeneration() != gen { return }
        pushWithRetry(.packet(b, generation: gen), kind: k, generation: gen)
    }

    /// 文件读完了：往两条包队列的**尾部**各放一个流结束标记。
    ///
    /// 关键点：这里**不碰解码器**。冲刷由解码线程在消费完自己的队列后自行完成
    /// （见 PacketItem 的注释 —— 早一步 flush 会把参考帧冲掉，画面就卡在开头）。
    private func signalEndOfStream(generation gen: Int) {
        stateLock.lock(); eofReached = true; stateLock.unlock()
        pushWithRetry(.endOfStream(generation: gen), kind: .video, generation: gen)
        pushWithRetry(.endOfStream(generation: gen), kind: .audio, generation: gen)
    }

    private enum PacketKind { case video, audio }

    private func pushWithRetry(_ item: PacketItem, kind: PacketKind, generation gen: Int) {
        let queue = (kind == .video) ? videoPacketQueue : audioPacketQueue
        while !isStopping {
            if queue.push(item, timeout: 0.05) { return }
            pushTimeouts += 1
            if currentGeneration() != gen { return }
            stateLock.lock()
            let hasPendingCmd = (seekRequested != nil || audioTrackRequest != nil || subtitleRequest != nil)
            stateLock.unlock()
            if hasPendingCmd { return }
        }
    }

    // MARK: - 视频解码线程

    private func videoLoop() {
        // Hold one decoded preroll frame: on VFR and long GOP inputs the
        // picture covering the requested instant can start before it.
        var preceding: DecodedVideoFrame?
        var decodingGeneration: Int?
        var seekingFirstFrame = true
        func deliver(_ frames: [DecodedVideoFrame], generation gen: Int, atEnd: Bool = false) {
            if decodingGeneration != gen {
                preceding = nil
                decodingGeneration = gen
                seekingFirstFrame = true
            }
            let floor = currentMinValidPTS
            for frame in frames {
                if frame.pts < floor {
                    if seekingFirstFrame { preceding = frame }
                    continue
                }
                if frame.pts > floor, var covering = preceding {
                    FilePlaybackTrace.active?.record("seekCover", generation: gen, pts: covering.pts, value: floor)
                    covering.pts = floor
                    enqueueFileFrame(covering, generation: gen)
                }
                preceding = nil
                seekingFirstFrame = false
                enqueueFileFrame(frame, generation: gen)
            }
            if atEnd, var covering = preceding {
                covering.pts = floor
                enqueueFileFrame(covering, generation: gen)
                preceding = nil
            }
        }
        while !isStopping {
            guard let item = videoPacketQueue.pop() else { return }
            if isStopping { return }
            switch item {
            case .endOfStream(let gen):
                // 队列已经排空，现在才是冲刷解码器的时机
                videoGate.enter()
                guard currentGeneration() == gen else { videoGate.leave(); continue }
                // 解码是本线程 autorelease 临时对象的大头（解码循环永不返回，
                // 块级自动释放池排不到）。用返回值式包池，不穿越控制流。
                let tail = autoreleasepool {
                    (try? videoDecoder?.decode(packet: nil)) ?? []
                }
                videoGate.leave()
                if currentGeneration() != gen { break }
                noteDecodedFrames(tail.count)
                deliver(tail, generation: gen, atEnd: true)
                // 流末哨兵：让调度线程把最后一个未配对的 prev 源帧提交出去，
                // 否则文件的最后一帧会永远停在调度线程手里。
                enqueueFileItem(.end(generation: gen), generation: gen)
                Self.trace("video: 已冲刷解码器，尾帧 \(tail.count) 张")

            case .packet(let box, let gen):
                videoGate.enter()
                guard currentGeneration() == gen else { videoGate.leave(); continue }
                let trace = FilePlaybackTrace.active
                trace?.record("decodeStart", generation: gen, sequence: Int(box.packet.pointee.pos))
                let frames = autoreleasepool {
                    (try? videoDecoder?.decode(packet: box.packet)) ?? []
                }
                trace?.record("decodeEnd", generation: gen, sequence: Int(box.packet.pointee.pos))
                videoGate.leave()
                if currentGeneration() != gen { continue }
                noteDecodedFrames(frames.count)
                deliver(frames, generation: gen)
            }
        }
    }

    private func enqueueFileFrame(_ frame: DecodedVideoFrame, generation gen: Int) {
        FilePlaybackTrace.active?.record("decoded", generation: gen, pts: frame.pts)
        let fps = videoDecoder?.frameRate ?? detail.video?.frameRate ?? 24
        enqueueFileItem(.frame(frame, generation: gen, fps: fps), generation: gen)
    }

    private func enqueueFileItem(_ item: FileFrameItem, generation gen: Int) {
        while !isStopping, currentGeneration() == gen {
            if fileInputQueue.push(item, timeout: 0.05) { return }
        }
    }

    private func fileProcessingLoop() {
        while !isStopping, let item = fileInputQueue.pop() {
            fileProcessingGate.enter()
            autoreleasepool {
                switch item {
                case .frame(let frame, let gen, let fps):
                    guard currentGeneration() == gen, !isStopping else { return }
                    processInterpolationFrame(frame, context: .videoFile(fps: fps), pipeline: fileInterpolation, generation: gen)
                case .end(let gen):
                    guard currentGeneration() == gen else { return }
                    if rifeThreadsStarted {
                        while !isStopping, currentGeneration() == gen {
                            if rifeInputQueue.push(.end(generation: gen), timeout: 0.05) { break }
                        }
                    }
                    stateLock.lock(); videoDrained = true; stateLock.unlock()
                }
            }
            fileProcessingGate.leave()
        }
    }

    private func enqueueCaptureFrame(_ frame: DecodedVideoFrame, contentFPS: Double) {
        processInterpolationFrame(frame,
            context: .captureCard(transportFPS: captureFPS, contentFPS: contentFPS), pipeline: captureInterpolation)
    }

    private func processInterpolationFrame(_ f: DecodedVideoFrame, context: FrameSourceContext,
                                            pipeline: FrameInterpolationPipeline, generation sourceGeneration: Int? = nil) {
        let gen = sourceGeneration ?? currentGeneration()
        guard gen == currentGeneration(), !isStopping else { return }
        let settings = pipeline.settings
        let fps = context.sourceFPS
        let targetFPS = settings.interpolationTargetFrameRate(source: fps)
        let needsInterpolation = context.needsInterpolation(enabled: settings.rifeRateMode != .off, targetFPS: targetFPS)

        // 补帧激活期间的端到端限流（对齐原版 RIFE60_MAX_AHEAD）：先压住解码
        // 领先量，再谈路由 —— 否则管线被灌满后 protect interval 会永久触发。
        if needsInterpolation, !context.isLive {
            rifeThrottleWait(generation: gen)
        }

        // Raw capture YUVS is displayed directly in Metal. Core ML needs NV12;
        // its conversion must work before any model/worker has finished loading.
        let pixelFormat = CVPixelBufferGetPixelFormatType(f.pixelBuffer)
        var isPacked422 = (pixelFormat == kCVPixelFormatType_422YpCbCr8_yuvs)
        var effectiveFrame = f
        if isPacked422, needsInterpolation, settings.interpolationBackend == .rifeCoreML {
            if let nv12 = try? pipeline.packed422.convert(f.pixelBuffer, fullRange: f.isFullRange) {
                effectiveFrame = DecodedVideoFrame(pixelBuffer: nv12, pts: f.pts,
                    isBT709: f.isBT709, colorSpaceCode: f.colorSpaceCode, isFullRange: f.isFullRange,
                    isInterpolated: f.isInterpolated, transferFunction: f.transferFunction, peakNits: f.peakNits)
                isPacked422 = false
            } else {
                notePacked422InterpolationSkipOnce()
            }
        }

        // ── HDR 转 SDR 色调映射 (Tone Mapping) ──
        // 若片源为 HDR (SMPTE ST 2084 PQ / HLG / BT.2020 10-bit)，且开启了 HDR 转 SDR (默认 auto 自动映射):
        // 先在 GPU 上将 10-bit HDR 画面转换映射为标准 BT.709 SDR 8-bit NV12 画面。
        // 这样不仅使 SDR 屏幕恢复丰满对比与鲜艳色彩，而且进入补帧引擎 (RIFE) 的画面
        // 是标准 SDR 域，保证光流运动估计与神经网络推理在最契合的 SDR 对比度与色彩空间下进行。
        let hdrMode = settings.hdrToneMapping
        if effectiveFrame.isHDR && hdrMode != .off {
            if let sdr = HDRToneMapper.shared.convertToSDR(effectiveFrame, mode: hdrMode) {
                if !didLogHDRToneMap {
                    didLogHDRToneMap = true
                    FileHandle.standardError.write(Data("[PlaybackEngine] 检测到 HDR (PQ/BT.2020) 视频，已激活 GPU Tone Mapping (\(hdrMode.title)) -> SDR BT.709，随后接入补帧引擎\n".utf8))
                }
                effectiveFrame = sdr
            }
        }

        if !context.isLive, needsInterpolation, previewOfferedGeneration != gen {
            previewOfferedGeneration = gen
            var preview = effectiveFrame
            preview.playbackGeneration = gen
            frameLock.lock()
            if fileBuffer.isBuffering && currentGeneration() == gen { filePreview = preview }
            frameLock.unlock()
        }

        // Do not join a cached pair across an off/on, backend or cadence switch.
        let backend = settings.interpolationBackend
        let selection = "\(backend.rawValue)|\(needsInterpolation)|\(settings.rifeRateMode.rawValue)|\(settings.rifeCustomTargetFps)"
        if pipeline.selectionKey != selection {
            pipeline.discardNativeHistory()
            pipeline.selectionKey = selection
        }
        guard needsInterpolation else {
            pushOutputs([effectiveFrame], generation: gen)
            return
        }

        let metalRuntime = backend == .odfVFI ? pipeline.odf : pipeline.rifeMetal
        if backend.usesRifeMetalRuntime,
           let frames = metalRuntime.interpolate(effectiveFrame,
                sourceFPS: fps,
                targetFPS: targetFPS,
                maxInputHeight: settings.interpolationFlowResolution.height) {
            pushOutputs(frames, generation: gen)
            return
        }

        if backend == .metalFX,
           let frames = pipeline.metalFX.interpolate(effectiveFrame,
                sourceFPS: fps,
                targetFPS: targetFPS,
                maxInferenceHeight: settings.interpolationFlowResolution.height,
                restoreSourceSize: context.isLive) {
            pushOutputs(frames, generation: gen)
            return
        }

        if backend == .vtOpticalFlow,
           let frames = pipeline.vtFlow.interpolate(effectiveFrame, sourceFPS: fps, targetFPS: targetFPS,
                maxInferenceHeight: settings.interpolationFlowResolution.height) {
            pushOutputs(frames, generation: gen)
            return
        }

        if settings.interpolationBackend == .appleVideoToolbox,
           let frames = pipeline.apple.interpolate(effectiveFrame, sourceFPS: fps,
                                                       targetFPS: targetFPS,
                                                       maxInferenceHeight: settings.interpolationFlowResolution.height,
                                                       restoreSourceSize: context.isLive,
                                                       preserveSourceResolution: context.isLive) {
            pushOutputs(frames, generation: gen)
            return
        }

        // 原生处理失败时，打包采集格式也要能进入真实 RIFE 回退链路。
        if settings.interpolationBackend != .rifeCoreML, isPacked422 {
            guard let converted = try? pipeline.packed422.convert(effectiveFrame.pixelBuffer,
                                                                   fullRange: effectiveFrame.isFullRange) else {
                notePacked422InterpolationSkipOnce()
                pushOutputs([effectiveFrame], generation: gen)
                return
            }
            effectiveFrame = DecodedVideoFrame(pixelBuffer: converted, pts: effectiveFrame.pts,
                isBT709: effectiveFrame.isBT709, colorSpaceCode: effectiveFrame.colorSpaceCode,
                isFullRange: effectiveFrame.isFullRange, isInterpolated: effectiveFrame.isInterpolated,
                transferFunction: effectiveFrame.transferFunction, peakNits: effectiveFrame.peakNits)
            isPacked422 = false
        }

        let effectivePixelFormat = CVPixelBufferGetPixelFormatType(effectiveFrame.pixelBuffer)
        let effectiveIs10Bit = (effectivePixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                                effectivePixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)

        if !context.isLive, !isPacked422, !pipeline.coreML.permanentlyFailed {
            pipeline.coreML.prewarmIfNeeded(settings: settings,
                sourceWidth: CVPixelBufferGetWidth(effectiveFrame.pixelBuffer),
                sourceHeight: CVPixelBufferGetHeight(effectiveFrame.pixelBuffer),
                fullRange: effectiveFrame.isFullRange, colorSpaceCode: effectiveFrame.colorSpaceCode,
                is10Bit: effectiveIs10Bit)
            let deadline = CACurrentMediaTime() + 30
            while !pipeline.coreML.isReady(settings: settings,
                sourceWidth: CVPixelBufferGetWidth(effectiveFrame.pixelBuffer),
                sourceHeight: CVPixelBufferGetHeight(effectiveFrame.pixelBuffer),
                fullRange: effectiveFrame.isFullRange, colorSpaceCode: effectiveFrame.colorSpaceCode,
                is10Bit: effectiveIs10Bit), !pipeline.coreML.permanentlyFailed, CACurrentMediaTime() < deadline {
                guard !isStopping, currentGeneration() == gen else { return }
                if settings.rifeRateMode == .off { pushOutputs([effectiveFrame], generation: gen); return }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        if !isPacked422,
           settings.rifeRateMode != .off,
           pipeline.coreML.isReady(settings: settings,
                                           sourceWidth: CVPixelBufferGetWidth(effectiveFrame.pixelBuffer),
                                           sourceHeight: CVPixelBufferGetHeight(effectiveFrame.pixelBuffer),
                                           fullRange: effectiveFrame.isFullRange,
                                           colorSpaceCode: effectiveFrame.colorSpaceCode,
                                           is10Bit: effectiveIs10Bit) {
            ensureRifePipeline()
            if let policy = captureLatencyPolicy {
                let dropped = rifeInputQueue.pushKeepingNewest(
                    [.frame(effectiveFrame, generation: gen, fps: fps)], limit: policy.inputCapacity)
                noteDroppedFrame(count: dropped)
                return
            }
            while !isStopping {
                if rifeInputQueue.push(.frame(effectiveFrame, generation: gen, fps: fps),
                                       timeout: 0.1) { return }
                if currentGeneration() != gen { return }
            }
            return
        }

        let framesToEnqueue: [DecodedVideoFrame]
        if isPacked422 {
            // 打包 4:2:2 转换失败：保留原帧，继续 Metal 直通显示。
            framesToEnqueue = [effectiveFrame]
        } else {
            // 引擎未就绪：后台拉起初始化（秒级），先用块匹配引擎顶着，就绪后热切换
            pipeline.coreML.prewarmIfNeeded(settings: settings,
                                                    sourceWidth: CVPixelBufferGetWidth(effectiveFrame.pixelBuffer),
                                                    sourceHeight: CVPixelBufferGetHeight(effectiveFrame.pixelBuffer),
                                                    fullRange: effectiveFrame.isFullRange,
                                                    colorSpaceCode: effectiveFrame.colorSpaceCode,
                                                    is10Bit: effectiveIs10Bit)
            framesToEnqueue = pipeline.fallback.interpolate(incoming: effectiveFrame, settings: settings, sourceFrameRate: fps)
        }
        pushOutputs(framesToEnqueue, generation: gen)
    }

    // MARK: 真·RIFE 流水线线程体

    /// 按需拉起 RIFE 流水线线程（一次；shutdownPipeline 关闭后复位）。
    private func ensureRifePipeline() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !stopRequested, !rifeThreadsStarted else { return }
        rifeThreadsStarted = true
        // 分配队列和登记线程组也在锁内完成，避免停止时漏掉刚启动的 worker。
        rifeJobQueues = rifeWorkerQueues.map { _ in BoundedQueue<RifeJob>(capacity: Self.rifeMaxInflight) }
        rifeGroup.enter()
        rifeDispatchQueue.async { [weak self] in
            defer { self?.rifeGroup.leave() }
            self?.rifeDispatchLoop()
        }
        rifeGroup.enter()
        rifeEmitQueue.async { [weak self] in
            defer { self?.rifeGroup.leave() }
            self?.rifeEmitLoop()
        }
        for i in 0..<rifeWorkerQueues.count {
            rifeGroup.enter()
            rifeWorkerQueues[i].async { [weak self] in
                defer { self?.rifeGroup.leave() }
                self?.rifeWorkerLoop(i)
            }
        }
    }

    /// 调度线程：组帧对 → 决定插值时间戳 → 按 seq 提交（乱序执行、按序回收）。
    private func rifeDispatchLoop() {
        var prev: DecodedVideoFrame?
        var prevLuma: [UInt8]?
        var prevGen = -1
        var seq = 0
        var diag = 0
        var fileGrid = FilePlaybackFrameGrid()
        var cursor = -1.0   // 时间轴重采样游标：严格对齐目标帧率网格

        func submit(_ f0: DecodedVideoFrame, _ f1: DecodedVideoFrame,
                    ticks: [CoreMLRIFEEngine.RifeTick],
                    itemGen: Int, itemFps: Double, settings: PlaybackSettings, includeSource: Bool? = nil) {
            let workers = min(rifeWorkerQueues.count, coreMLInterpolator.workerCount)
            // One active pair and one queued pair per file worker keep decoded
            // surfaces bounded and limit stale work when seeking.
            let limit = captureLatencyPolicy?.maxInflightPairs ?? min(Self.rifeMaxInflight, 2 * workers)
            guard rifeReorder.waitCapacity(limit) else { return }
            // 真实神经网络推理（由 waitCapacity 硬限背压调控，杜绝盲目降级削杀真推理）
            let t = ticks
            let job = RifeJob(seq: seq, generation: itemGen,
                              workerIndex: FilePlaybackBufferPolicy.workerIndex(sequence: seq, workers: workers),
                              f0: f0, f1: f1, ticks: t,
                              includeSourceFrame: includeSource ?? (seq == 0 || t.isEmpty
                                  || !settings.rifeRateMode.needsTimelineResample(sourceFPS: itemFps)),
                              fps: itemFps, settings: settings)
            seq += 1
            FilePlaybackTrace.active?.record("job", generation: itemGen, sequence: job.seq, pts: f0.pts,
                                             value: Double(ticks.filter(\.runChain).count))
            rifeReorder.submit(seq: job.seq)
            while !isStopping {
                if rifeJobQueues[job.workerIndex].push(job, timeout: 0.05) { return }
                if currentGeneration() != itemGen {
                    rifeReorder.push(seq: job.seq, gen: itemGen, frames: [])
                    return
                }
            }
            // 流水线退出时填充空结果，杜绝重排线程死等看门狗
            rifeReorder.push(seq: job.seq, gen: itemGen, frames: [])
        }

        while !isStopping {
            if let policy = captureLatencyPolicy,
               !rifeReorder.waitCapacity(policy.maxInflightPairs) { break }
            guard let item = rifeInputQueue.pop() else {
                break
            }
            if isStopping { break }
            // 本调度循环只做 PTS 算术与稀疏采样（纯 Swift 对象，无 autorelease
            // 积压），重活都在 worker 侧并在那里排池 —— 这里刻意不加池：
            // autoreleasepool 是闭包，continue 无法穿越它。
            let gen = currentGeneration()

            switch item {
            case .end(let eGen):
                // 流末哨兵：把最后一个还没配对的 prev 源帧提交出去（空 ticks → 仅直通）
                if gen == eGen, let p = prev, gen == prevGen, fileGrid.needsTail(at: p.pts) {
                    submit(p, p, ticks: [], itemGen: gen, itemFps: 0, settings: pipelineSettings)
                }
                prev = nil; prevLuma = nil; cursor = -1

            case .frame(let f, let itemGen, let fps):
                if itemGen != gen { continue }
                if gen != prevGen {
                    prev = nil; prevLuma = nil; cursor = -1; prevGen = gen
                    fileGrid = FilePlaybackFrameGrid()
                }

                guard let p = prev else {
                    prev = f
                    if pipelineSettings.inputKind == .videoFile && pipelineSettings.rifeTransitionDetection {
                        prevLuma = CoreMLRIFEEngine.sampleDownscaledLuma(from: f.pixelBuffer)
                    }
                    continue
                }
                let settings = pipelineSettings
                let timeline = settings.rifeRateMode.needsTimelineResample(sourceFPS: fps)
                let fileTimeline = settings.inputKind == .videoFile && timeline
                if fileTimeline && f.pts <= p.pts { continue }
                prev = f

                var ticks: [CoreMLRIFEEngine.RifeTick] = []
                let dt = f.pts - p.pts
                if captureLatencyPolicy != nil, dt > 3.0 / max(1, captureContentFPS) {
                    // 过载或断流后的大间隔不补生成过去几十个 tick，立即回到新帧再继续补帧。
                    cursor = f.pts
                    prevLuma = nil
                    submit(f, f, ticks: [], itemGen: gen, itemFps: fps, settings: settings)
                    continue
                }
                var skip = (dt <= 0.001 || dt > 1.0)   // 倒退/跳变（seek 等）→ 直通

                // 镜头转场保护（调度线程独占 prevLuma，无共享状态）
                let luma = CoreMLRIFEEngine.sampleDownscaledLuma(from: f.pixelBuffer)
                if !skip, settings.rifeTransitionDetection,
                   let pl = prevLuma, luma.count == pl.count {
                    var diffSum = 0.0
                    for i in 0..<luma.count { diffSum += abs(Double(luma[i]) - Double(pl[i])) }
                    if diffSum / Double(luma.count * 255) > settings.rifeSceneThreshold { skip = true }
                }
                prevLuma = luma

                let similar = !skip && settings.rifeStaticFrameSkip && CoreMLRIFEEngine.areFramesSimilar(
                    p.pixelBuffer, f.pixelBuffer, threshold: min(settings.rifeStaticThreshold * 0.05, 0.0008))
                rifeLastBranch = timeline ? "网格" : (similar ? "静帧" : "定比")
                rifeLastFps = fps
                if fileTimeline {
                    let target = settings.interpolationTargetFrameRate(source: fps)
                    fileGrid.visit(from: p.pts, through: f.pts, targetFPS: target) { pts, alpha in
                        // Hold the outgoing shot until the cut, including consecutive cuts.
                        let phase: Float = skip && pts < f.pts - 1e-7 ? 0 : alpha
                        ticks.append(.init(pts: pts, alpha: phase,
                                           runChain: !skip && !similar && alpha >= 0.10 && alpha <= 0.90))
                    }
                    if ticks.isEmpty { continue }
                } else if !skip {
                    if timeline {
                        // 时间轴连续重采样（60/120/自定义）：tick 严格对齐目标帧率网格
                        //（1/60s = 16.667ms），每个落在 (0.04, 0.96) 内的网格点都跑**真**
                        // 神经网络合成 —— 即「全真 60 帧 / 120 帧」。端点附近的网格点
                        //（alpha < 0.04 或 > 0.96）与相邻源帧几乎重合，复制即可、零开销。
                        //
                        // 主机30模式已在采集入口固定隔帧取样；这里每对插入一个中间帧。
                        // 24fps 影片 → 60fps 每对插 2 个真网格点（48 对/秒），超出预算时由
                        // protect-interval 逐对优雅直通（偶发重复帧，不冻结），不会卡死。
                        let targetFPS: Double
                        switch settings.rifeRateMode {
                        case .fps60: targetFPS = 60.0
                        case .fps120: targetFPS = 120.0
                        case .customFps: targetFPS = max(10.0, min(240.0, settings.rifeCustomTargetFps))
                        default: targetFPS = 60.0
                        }
                        let step = 1.0 / targetFPS
                        if cursor < 0 || abs(p.pts - cursor) > 0.5 { cursor = p.pts }
                        while cursor + step <= f.pts + 0.0001 {
                            cursor += step
                            let alpha = Float(max(0.0, min(1.0, (cursor - p.pts) / dt)))
                            // 端点网格点（alpha≤0.10 / ≥0.90）离源帧 ≤3ms，源帧本身就会上屏，
                            // 复制即可 —— 绝不跑网络。旧界 0.96 在采集帧间隔抖动（dt 30~36ms）
                            // 下会让大量 alpha≈0.93 的「准重复帧」跑真推理：30fps 源每对平均
                            // 1.3~1.7 次推理 → 40~50 次/秒，超出 ANE 双实例 ~44 对/秒预算 →
                            // protect-interval 频繁触发 → 输出被压到 ~46fps（实测复现）。
                            // 收紧到 0.90 后 30fps 源稳态每对恰 1 次推理，与 2X 同预算 → 真 60。
                            ticks.append(.init(pts: cursor, alpha: alpha,
                                               runChain: !similar && alpha >= 0.10 && alpha <= 0.90))
                        }
                    } else if similar {
                        // 静止画面：垫一帧拷贝，不跑网络
                        ticks = [.init(pts: p.pts + dt * 0.5, alpha: 0.5, runChain: false)]
                    } else {
                        for a in CoreMLRIFEEngine.fractionalAlphas(mode: settings.rifeRateMode) {
                            ticks.append(.init(pts: p.pts + Double(a) * dt, alpha: a, runChain: true))
                        }
                    }
                }
                rifeChainTickCount += ticks.filter { $0.runChain }.count

                submit(p, f, ticks: ticks, itemGen: gen, itemFps: fps, settings: settings,
                       includeSource: fileTimeline ? false : nil)
            }

            diag += 1
            let needLog = (diag % 200 == 0)
                        || (MemoryFootprint.currentMB() > 4000 && diag % 50 == 0)
            if needLog {
                let ahead = videoPacketQueue.count + rifeInputQueue.count
                          + 2 * rifeReorder.inflight + frameQueue.count
                NSLog("[RIFE60] 足迹 %.0f MB | 领先量 %d 输入%d 在途%d 帧队列%d | 重排待发 %d "
                      + "| 直通 %d 插帧 %d 真推理 %d | 模式 %@ 源fps %.1f 分支 %@ | 解码包 %d | %@",
                      MemoryFootprint.currentMB(), ahead, rifeInputQueue.count,
                      rifeReorder.inflight, frameQueue.count, rifeReorder.pendingCount,
                      rifeBehindFrames, coreMLInterpolator.totalInterpolatedFrames,
                      rifeChainTickCount,
                      String(describing: pipelineSettings.rifeRateMode),
                      rifeLastFps, rifeLastBranch,
                      videoPacketQueue.count, coreMLInterpolator.poolStatsText())
            }
        }
    }

    /// worker：从自己的作业队列取帧对，调用独立 Engine 实例并行推理。
    private func rifeWorkerLoop(_ index: Int) {
        while !isStopping {
            guard let job = rifeJobQueues[index].pop() else {
                break
            }
            if isStopping { break }
            // 每对帧推理是 autorelease 临时对象的大头（CoreML 输出数组、
            // MLFeatureValue、字典…）：本循环永不返回，必须手动排池，否则
            // 每对 ~27MB 的堆内存会永久堆积（实测 1.3GB/s）。
            autoreleasepool {
            var out: [DecodedVideoFrame] = []
            if currentGeneration() == job.generation {
                FilePlaybackTrace.active?.record("workerStart", generation: job.generation, sequence: job.seq)
                out = coreMLInterpolator.runPair(workerIndex: index,
                                                      f0: job.f0, f1: job.f1,
                                                      ticks: job.ticks, settings: job.settings,
                                                      includeSourceFrame: job.includeSourceFrame)
            }
            FilePlaybackTrace.active?.record("workerEnd", generation: job.generation, sequence: job.seq)
            rifeReorder.push(seq: job.seq, gen: job.generation, frames: out)
            }
        }
        Self.log("RIFE worker\(index) 线程退出: 关闭=\(isStopping)")
    }

    /// 出口线程：按 seq 从重排缓冲取结果，按序推入 frameQueue。
    private func rifeEmitLoop() {
        while !isStopping {
            guard let r = rifeReorder.next() else {
                break
            }
            if isStopping { break }
            if currentGeneration() != r.gen { continue }
            // 同上：永不返回的循环块，每轮手动排池
            autoreleasepool {
                pushOutputs(r.frames, generation: r.gen)
            }
        }
        Self.log("RIFE 出口线程退出: 关闭=\(isStopping)")
    }

    /// 统一出口：把（可能含插帧的）帧序列按序推入 frameQueue，并处理
    /// 采集模式的防积压限流与音频预缓冲唤醒。解码线程与 RIFE 出口线程共用。
    private func pushOutputs(_ framesToEnqueue: [DecodedVideoFrame], generation gen: Int) {
        let settings = pipelineSettings
        let isInterpolating = (settings.rifeRateMode != .off)
        if captureLatencyPolicy != nil {
            guard currentGeneration() == gen, !isStopping else { return }
            if framesToEnqueue.contains(where: \.isInterpolated) {
                frameLock.lock()
                waitingForFirstCapturePair = false
                captureWarmupPreview = nil
                frameLock.unlock()
            }
            let frames = framesToEnqueue.filter { $0.pts >= currentMinValidPTS }
            let dropped = frameQueue.pushKeepingNewest(frames, limit: captureOutputCapacity)
            noteDroppedFrame(count: dropped)
            return
        }
        let floor = currentMinValidPTS
        for outFrame in framesToEnqueue {
            // 换代（seek/切轨）后仍在本函数里的残留帧直接丢弃
            if currentGeneration() != gen { return }
            if outFrame.pts < floor { continue }
            if let last = lastPushedPTS, outFrame.pts < last {
                Self.log("🚨🚨🚨 BACKWARD PTS DETECTED in pushOutputs! last=\(last) cur=\(outFrame.pts) diff=\(outFrame.pts - last)")
            }
            lastPushedPTS = outFrame.pts
            // 补帧模式防积压门限：若渲染卡顿导致积压超过 10 帧，适度弹出最旧 1 帧限流防爆，但不暴利清空
            if isCaptureMode && isInterpolating && frameQueue.count >= 10 {
                _ = frameQueue.tryPop()
            }
            var queuedFrame = outFrame
            queuedFrame.playbackGeneration = gen
            if let trace = FilePlaybackTrace.active, !isCaptureMode {
                trace.record("outputReady", generation: gen, pts: outFrame.pts)
            }
            while !isStopping {
                if frameQueue.push(queuedFrame, timeout: 0.1, limit: fileBufferPolicy.capacity) { break }
                if currentGeneration() != gen { return }
            }
        }

        // 原版 startRIFEAudioAfterPrebufferIfNeeded:
        // 当补帧开启且队列已缓冲足够帧数时，唤醒音频播放，避免音频抢跑
        let prebufferTarget = (pipelineSettings.rifeRateMode != .off) ? 8 : 3
        if !audioPrebufferDone && frameQueue.count >= prebufferTarget && fileAudioMayStart {
            audioPrebufferDone = true
            if Self.pauseDiagEnabled {
                Self.log("[pushOutputs] 预缓冲达成 → audioPrebufferDone=true（帧队列 \(frameQueue.count)）"
                         + "，wantPlaying=\(isWantPlaying) audioOut=\(audioOutput?.debugStateText ?? "无")")
            }
            if isWantPlaying, let out = audioOutput, !out.isPlaying {
                out.play()
            }
        }
    }

    // MARK: - 音频解码线程

    private func audioLoop() {
        while !isStopping {
            guard let item = audioPacketQueue.pop() else { return }
            if isStopping { return }
            switch item {
            case .endOfStream(let gen):
                // 与 demux/worker/emit 同因：本循环永不返回（pop 会阻塞），
                // 每包解码产生的 PCM 缓冲与桥接对象要靠手动排池才不会永久堆积。
                autoreleasepool {
                    audioGate.enter()
                    defer { audioGate.leave() }
                    guard currentGeneration() == gen else { return }
                    let tail = audioDecoder?.decode(packet: nil) ?? []
                    if currentGeneration() != gen { return }
                    scheduleAudio(tail)
                    stateLock.lock(); audioDrained = true; stateLock.unlock()
                    Self.trace("audio: 已冲刷解码器，尾块 \(tail.count) 个")
                }

            case .packet(let box, let gen):
                // 池里不能直接 continue —— 用返回值告诉外面要不要继续限流
                let scheduled = autoreleasepool { () -> Bool in
                    audioGate.enter()
                    defer { audioGate.leave() }
                    guard currentGeneration() == gen else { return false }
                    let chunks = audioDecoder?.decode(packet: box.packet) ?? []
                    if currentGeneration() != gen { return false }
                    scheduleAudio(chunks)
                    return true
                }
                if scheduled { throttleAudio() }
            }
        }
    }

    private func scheduleAudio(_ chunks: [PCMChunk]) {
        guard let out = audioOutput, !chunks.isEmpty else { return }
        // seek 之后要丢掉目标点之前的音频，理由见 applySeek 里那段注释：
        // 容器只能跳到早先的关键帧时，解码器会先吐出一大段旧音频，
        // 全部排进播放器就会把音频锚点带回到 0，时钟随之错乱。
        // floor 与视频侧的 minValidPTS 是同一个值，保证音画丢弃点一致。
        let floor = currentMinValidPTS
        var scheduledAny = false
        for decoded in chunks {
            guard let chunk = decoded.starting(at: floor) else { continue }
            anchorLock.lock()
            if !audioBuffersScheduled {
                audioAnchorPTS = chunk.pts
                audioBuffersScheduled = true
                Self.trace(String(format: "audio: 锚点=%.3fs（本块 pts=%.3f, 时长 %.3f）",
                                  chunk.pts, chunk.pts, chunk.duration))
            }
            anchorLock.unlock()

            if out.schedule(chunk) {
                scheduledAny = true
                clock.scheduledAudioEnd = max(clock.scheduledAudioEnd, chunk.endPTS)
            }
        }
        guard scheduledAny else { return }
        if isWantPlaying, !out.isPlaying, fileAudioMayStart {
            if Self.pauseDiagEnabled {
                Self.log("[scheduleAudio] 排入后唤醒音频：rife=\(pipelineSettings.rifeRateMode != .off) "
                         + "帧队列=\(frameQueue.count) prebuffer=\(audioPrebufferDone)")
            }
            let rifeActive = isCaptureMode && pipelineSettings.rifeRateMode != .off
            if rifeActive {
                // 原版 startRIFEAudioAfterPrebufferIfNeeded:
                // 等待插帧队列预缓冲足够帧数，再启动音频播放
                // 彻底消除音频抢跑导致的画面追赶、掉帧与抽搐
                let prebufferTarget = 8
                if frameQueue.count >= prebufferTarget || audioPrebufferDone {
                    audioPrebufferDone = true
                    out.play()
                }
            } else {
                out.play()
            }
        }
    }

    /// 音频排得太超前就等一等 —— 这是音频侧唯一的限流点。
    ///
    /// 超前量**必须用未夹取的音频时钟**算。`clock.currentTime()` 在音频掉出
    /// 「已排队区间」时会被夹到 scheduledAudioEnd 上，超前量恒等于 0，限流器直接
    /// 失效（详见 AVSyncClock.rawAudioTime 的注释）。失效后果实测是：音频被一口气
    /// 排到 580 秒开外（约 80 倍速），期间音频包队列被灌满 → 解封装线程卡死在
    /// 音频队列上 → 视频包彻底断供 → 末帧停在 8.36s，画面冻死 14 秒。
    ///
    /// 这里刻意**不加**「队列太深就放行」的旁路：本线程是这条队列唯一的消费者，
    /// 放行等于取消限流，音频会继续以几十倍速排下去（实测排到 580s）。队列深度
    /// 的账由 audioPacketQueue 的容量来算（128 包），不是在这里。
    private func throttleAudio() {
        var blockedSince: TimeInterval = 0
        var warned = false
        while !isStopping {
            let ahead = clock.scheduledLead()
            if ahead < 0.9 { return }

            // 自救：这个循环在等「已排音频被消耗」，而消耗的前提是 player 真的在渲染。
            // 进入播放态但节点没跑时，两者互为死锁 —— 循环不放行就不排新 buffer，
            // 不排 buffer 就没人调 play()，player 不渲染则超前量永远算不出真实值。
            // 每轮补一次起播（内部幂等），循环就能自然解开。
            if isWantPlaying, fileAudioMayStart, let out = audioOutput, !out.isPlaying {
                out.play()
            }

            if blockedSince == 0 {
                blockedSince = Date.timeIntervalSinceReferenceDate
            } else if !warned, Date.timeIntervalSinceReferenceDate - blockedSince > 1.0 {
                warned = true
                Self.trace(String(format: "audio: 限流阻塞中 —— 超前 %.3fs（排到 %.3f / 当前 %.3f / 队列 %d 包）",
                                  ahead, clock.scheduledAudioEnd, clock.currentTime(),
                                  audioPacketQueue.count))
                if Self.pauseDiagEnabled {
                    // 这条是暂停恢复死锁的「卡在哪」证词：一旦音频线程停在这里，
                    // 而 player 又没人唤醒，ahead 永远算不出真实值（renderedSeconds 为 nil），
                    // 循环就再也退不出去。
                    Self.log("[throttleAudio] 阻塞中 —— " + String(format: "超前 %.2fs", ahead)
                             + "，wantPlaying=\(isWantPlaying) "
                             + (audioOutput?.debugStateText ?? "无"))
                }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    // MARK: - Seek

    private func applySeek(_ target: Double) {
        defer {
            stateLock.lock(); isApplyingFileSeek = false; stateLock.unlock()
        }
        guard let src = source else { return }

        stateLock.lock()
        generation &+= 1
        FilePlaybackTrace.active?.record("seekGeneration", generation: generation, pts: target)
        minValidPTS = target
        stateLock.unlock()
        audioGate.freezeAndWait()
        audioOutput?.flush()

        // 0. **先给所有输入包、帧队列与补帧流水线彻底松绑，再谈冻结**
        //
        // 顺序至关重要：
        // 必须在 freezeAndWait 之前将 packet 队列与 RIFE 重排/作业队列全部 flush 并唤醒，
        // 否则解码线程很可能还在消费旧 packet、或者调度线程正阻塞在 rifeReorder.waitCapacity 上，
        // 导致 videoGate.freezeAndWait 触发长达 5 秒的超时等待，造成进度条拖动严重卡死。
        videoPacketQueue.flush()
        audioPacketQueue.flush()
        frameQueue.flush()
        fileInputQueue.flush()
        fileProcessingGate.freezeAndWait()
        lastPushedPTS = nil
        rifeInputQueue.flush()
        rifeReorder.discardPending()
        rifeJobQueues.forEach { $0.flush() }
        rifeEngine.reset()
        appleInterpolator.reset()
        vtFlowInterpolator.reset()
        metalFXInterpolator.reset()
        rifeMetalInterpolator.reset()
        nativeInterpolationSelection = nil
        coreMLInterpolator.reset()

        // 1. 冻结两把门：等在途单次解码结束，之后独占所有 context (此时旧包已清空，毫秒级即可获得)
        videoGate.freezeAndWait()

        // 2. 状态复位与重置
        frameLock.lock(); pendingFrame = nil; lastPresentedPTS = -1; loggedFirstFrame = false; audioPrebufferDone = false; frameLock.unlock()
        frameLock.lock(); filePreview = nil; fileBuffer = FilePlaybackBufferState(); frameLock.unlock()
        anchorLock.lock(); audioAnchorPTS = nil; audioTimeOffset = 0; audioBuffersScheduled = false; anchorLock.unlock()

        // 3. 真正寻址 + 重置解码器与重采样器
        let seekRC = src.seek(to: target)
        Self.trace("seek: \(String(format: "%.3f", target))s → rc=\(seekRC) · \(src.lastSeekDescription)")
        postSeekPacketLog = 8
        videoDecoder?.reset()
        audioDecoder?.reset()
        // 字幕解码器也要清：它可能正卡着半条事件（例如 SubRip 的一个多行块）。
        subtitleDecoder?.reset()
        // 但光清解码器**不够** —— 还得把 libass 的 track 整个重建。
        //
        // 上面那句注释原来写的是「track 不需要清」，那话对了一半：
        // 对**渲染结果**而言确实不用清（libass 按时间查事件，多留的事件不会显示错），
        // 但漏了「重读会重复投递」这一半 —— 本工程的 MKV 只有第 0 帧标了 key，
        // seek 实际是「从头重读」，于是 0→target 的字幕会被再喂一次，
        // 而 track 只增不减，同一条事件就变成了两条。
        // 实测：加这一步之前，一次 seek 让事件数从 3 变 6。详见 resetTrack 的注释。
        subtitleRenderer?.resetTrack()

        // 4. 音频输出丢弃旧缓冲；时间轴锚回目标点
        // 注意：这里**不能**把 scheduledAudioEnd 预设为目标值。
        //
        // 有些容器的关键帧标记是坏的（实测的 MKV 就是：只有第 0 帧标了 key），
        // 于是 avformat 只能跳回文件开头的关键帧，真正的「跳到 5s」要靠
        // **解码并丢弃到 5s** 来完成（ffmpeg CLI 的 -ss 也是这么干的）。
        // 这种情况下解码线程会先吐出一大段 pts < target 的音频；如果这里把
        // scheduledAudioEnd 预置成 target，就会和真实音频锚点（≈0）打架，
        // throttleAudio 会误判「超前 5 秒」把音频线程永久堵死。
        // 正确做法：让 scheduledAudioEnd 从 0 起步，由真实排入的音频推进
        //（scheduleAudio 里用 minValidPTS 把 target 之前的块丢掉）。
        clock.scheduledAudioEnd = 0
        clock.reset(to: target)

        stateLock.lock(); eofReached = false; videoDrained = false; audioDrained = false
        let playing = wantPlaying; stateLock.unlock()

        // 5. 解冻。音频的 play() 由解码线程在排入第一个 buffer 后触发，
        //    避免「无 buffer 时 playerTime 空转」把时钟带飞。
        videoGate.unfreeze()
        audioGate.unfreeze()
        fileProcessingGate.unfreeze()

        Self.trace(String(format: "seek: 目标 %.3fs，锚点=%d，scheduledAudioEnd=%.3f，generation=%d",
                          target, audioBuffersScheduled ? 1 : 0, clock.scheduledAudioEnd, currentGeneration()))

        if !playing { audioOutput?.pause() }

        // 新位置的时钟从头走，停摆计时也要跟着归零，
        // 否则刚 seek 完就可能被兜底判成「放完」。
        resetEOSStallWatch()

        PlaybackEngine.trace(String(
            format: "seek 完成: 足迹 %.0f MB，重排待发 %d，在途 %d",
            MemoryFootprint.currentMB(), rifeReorder.pendingCount, rifeReorder.inflight))
    }

    // MARK: - 字幕（Phase 3）

    private var subtitleRenderer: SubtitleRenderable? {
        get { subtitleLock.lock(); defer { subtitleLock.unlock() }; return subtitleRendererStorage }
        set {
            subtitleLock.lock(); defer { subtitleLock.unlock() }
            // 摘掉 renderer 时屏幕上还留着它画的最后一层。`renderSubtitle` 返回 nil 的
            // 语义是「画面没变，继续用你手里那张纹理」—— 拿它清屏会得到一张永不消失的字幕。
            // 所以置一个一次性标志，让下一帧主动交一张全透明位图去擦。
            if subtitleRendererStorage != nil { subtitleClearPending = true }
            (newValue as? AssSubtitleRenderer)?.setAppearance(subtitleSettings)
            subtitleRendererStorage = newValue
        }
    }

    /// 见 `subtitleRenderer` 的 setter：置位后由下一帧的 `renderSubtitle` 消费。
    /// 与 `subtitleRendererStorage` 同锁保护（主线程读、解封装线程写）。
    private var subtitleClearPending = false

    // MARK: - 音轨控制（Phase 3.5）

    /// 选中一条音轨。`-1` = 静音/禁用声音。
    ///
    /// 主线程调用。真正的切换在解封装线程执行（见 `applyAudioTrackRequest`）。
    func selectAudioTrack(_ index: Int) {
        stateLock.lock(); audioTrackRequest = index; stateLock.unlock()
    }

    private func takeAudioTrackRequest() -> Int? {
        stateLock.lock(); defer { stateLock.unlock() }
        let r = audioTrackRequest
        if r != nil { isApplyingFileSeek = true }
        audioTrackRequest = nil
        return r
    }

    private func applyAudioTrackRequest(_ index: Int) {
        defer {
            stateLock.lock(); isApplyingFileSeek = false; stateLock.unlock()
        }
        guard let src = source else { return }

        let targetTime = clock.currentTime()

        videoGate.freezeAndWait()
        audioGate.freezeAndWait()

        let success = src.setAudioStream(index)
        stateLock.lock()
        _selectedAudioStreamIndex = success ? index : -1
        _detail = src.detail()
        stateLock.unlock()

        audioDecoder = nil
        if success, let par = src.codecParameters(at: index) {
            do {
                let dec = try AudioDecoder(parameters: par, timeBase: src.audioTimeBase)
                audioDecoder = dec
                Self.log("音轨：已切换到 #\(index)（\(dec.codecName) · \(src.audioSampleRate)Hz / \(src.audioChannels)ch）")
            } catch {
                Self.log("音轨：解码器建立失败 — \(error.localizedDescription)")
            }
        } else {
            Self.log("音轨：已关闭")
        }

        clock.hasAudio = (audioDecoder != nil && audioOutput != nil)

        stateLock.lock()
        generation &+= 1
        minValidPTS = max(0, targetTime)
        stateLock.unlock()

        videoPacketQueue.flush()
        audioPacketQueue.flush()
        frameQueue.flush()
        fileInputQueue.flush()
        fileProcessingGate.freezeAndWait()
        lastPushedPTS = nil
        rifeInputQueue.flush()
        rifeReorder.discardPending()
        rifeEngine.reset()
        appleInterpolator.reset()
        vtFlowInterpolator.reset()
        metalFXInterpolator.reset()
        rifeMetalInterpolator.reset()
        nativeInterpolationSelection = nil
        coreMLInterpolator.reset()
        frameLock.lock()
        filePreview = nil
        pendingFrame = nil
        lastPresentedPTS = -1
        loggedFirstFrame = false
        fileBuffer = FilePlaybackBufferState()
        audioPrebufferDone = false
        frameLock.unlock()
        anchorLock.lock(); audioAnchorPTS = nil; audioTimeOffset = 0; audioBuffersScheduled = false; anchorLock.unlock()

        _ = src.seek(to: targetTime)
        videoDecoder?.reset()
        audioDecoder?.reset()
        subtitleDecoder?.reset()
        subtitleRenderer?.resetTrack()

        audioOutput?.flush()
        clock.scheduledAudioEnd = 0
        clock.reset(to: targetTime)

        stateLock.lock()
        eofReached = false
        videoDrained = false
        audioDrained = false
        stateLock.unlock()

        videoGate.unfreeze()
        audioGate.unfreeze()
        fileProcessingGate.unfreeze()
    }

    /// 选中一条内封字幕轨。`-1` = 关闭字幕。
    ///
    /// 主线程调用。真正的切换在解封装线程做（见 `applySubtitleRequest`）——
    /// 这里只记下请求，因为切轨要动 `MediaFileSource` 的流索引和字幕解码器，
    /// 两者都归那个线程所有。
    func selectSubtitleTrack(_ index: Int) {
        stateLock.lock(); subtitleRequest = .internalTrack(index); stateLock.unlock()
    }

    /// 关闭字幕。关字幕也是一种「选择」，界面上要能选中它并回显勾。
    func disableSubtitles() { selectSubtitleTrack(-1) }

    /// 加载外挂字幕文件。
    func loadExternalSubtitle(url: URL) {
        stateLock.lock(); subtitleRequest = .externalFile(url); stateLock.unlock()
    }

    func updateSubtitleSettings(_ settings: SubtitleSettings) {
        subtitleLock.lock(); defer { subtitleLock.unlock() }
        (subtitleRendererStorage as? AssSubtitleRenderer)?.setAppearance(settings)
        subtitleSettings = settings
    }

    /// 渲染「此刻」的字幕层。**主线程**（MTKView 的 draw 回调）调用。
    ///
    /// - Returns: nil 表示画面没变，调用方继续用手里那张纹理。
    func renderSubtitle(at time: Double, width: Int, height: Int) -> SubtitleBitmap? {
        // 先取一次引用：拿到之后即使解封装线程把属性换成新实例，ARC 也保证
        // 这个本地引用指向的对象还活着（旧 renderer 的 deinit 会推迟到本次调用结束）。
        subtitleLock.lock()
        let renderer = subtitleRendererStorage
        let subtitleTime = subtitleSettings.subtitleTime(for: time)
        let needClear = subtitleClearPending
        if needClear { subtitleClearPending = false }
        subtitleLock.unlock()

        // A fast track switch can install its new renderer before the next tick.
        // Discard the previous track's texture before applying the new dirty regions.
        if needClear { return SubtitleBitmap.transparent(width: width, height: height) }
        return renderer?.render(at: subtitleTime, width: width, height: height)
    }

    /// 与 `renderSubtitle` 相同，但**无视 libass 的「没变化」**，一定合成一张出来。
    /// 只给 dev 验收用（`MP_DUMP_STATS` 的「主动」那一行），渲染循环不要用它。
    func subtitleSnapshot(at time: Double, width: Int, height: Int) -> SubtitleBitmap? {
        subtitleLock.lock()
        let renderer = subtitleRendererStorage
        let subtitleTime = subtitleSettings.subtitleTime(for: time)
        subtitleLock.unlock()
        return renderer?.snapshot(at: subtitleTime, width: width, height: height)
    }

    /// 字幕状态的一句话描述，给 `MP_DUMP_STATS` 用。
    var subtitleDebugSummary: String {
        guard let s = subtitleRenderer else {
            return externalSubtitleName.map { "外挂 \($0)（渲染器未建立）" } ?? "无字幕"
        }
        let index = selectedSubtitleStreamIndex
        let which = index >= 0 ? "内封轨 #\(index)" : (externalSubtitleName ?? "—")
        return "\(which) · \(s.debugSummary())"
    }

    // MARK: 字幕：由解封装线程执行

    private func takeSubtitleRequest() -> SubtitleRequest? {
        stateLock.lock(); defer { stateLock.unlock() }
        let r = subtitleRequest
        subtitleRequest = nil
        return r
    }

    /// 开文件时建立字幕管线。**必须在 `startThreads` 之前调用**（见 `open` 的注释）。
    private func setupSubtitlePipeline(source src: MediaFileSource) {
        subtitleDecoder?.close()
        subtitleDecoder = nil
        subtitleRenderer = nil
        setExternalSubtitleName(nil)

        let index = src.subtitleStreamIndex
        stateLock.lock(); _selectedSubtitleStreamIndex = index; stateLock.unlock()

        guard index >= 0, let par = src.codecParameters(at: index) else {
            Self.log("字幕：这个文件没有字幕轨")
            return
        }
        attachInternalTrack(index: index, parameters: par, source: src)
    }

    /// 建（或重建）内封字幕的解码器与渲染器。
    private func attachInternalTrack(index: Int,
                                     parameters: UnsafeMutablePointer<AVCodecParameters>,
                                     source src: MediaFileSource) {
        subtitleDecoder?.close()
        subtitleDecoder = nil
        subtitleRenderer = nil

        do {
            let dec = try SubtitleDecoder(parameters: parameters,
                                          timeBase: src.subtitleTimeBase,
                                          streamIndex: index)

            // ┌ 图形字幕（PGS / VobSub / DVB）在这里必须**提前退出**
            // │
            // │ 这类轨解出来的是**画好的位图**（AVSubtitleRect.type == SUBTITLE_BITMAP），
            // │ 而 libass 只认 ASS 事件行 —— 给它建 renderer，一条事件都进不去。
            // │
            // │ 代价却是实打实的：`ass_render_frame` 没有事件可画，但 frame 尺寸
            // │ 变了（首帧）之后 `change` 仍被判为非零，于是每帧都要重新合成：
            // │ `[UInt8](repeating: 0, count: w*h*4)` —— 4K 下 3584×2160×4 ≈ 29.5MB
            // │ 分配 + 逐字节清零，再整幅 `replace` 上传一次。
            // │ 实测（花样年华 4K HDR + PGS）：主线程 1232 个采样里 1035 个卡在这行，
            // │ CPU 112%、补帧彻底跟不上；把字幕关掉立刻回到 5.7%。
            // │
            // │ 所以这里判断依据必须是 `isBitmapCodec`（codec descriptor 的属性位），
            // │ 不能等 `decode` 里那个 `isBitmapSubtitle` —— 它要解过包才翻，太晚。
            // └
            let renderer: SubtitleRenderable
            if dec.isBitmapCodec {
                renderer = BitmapSubtitleRenderer()
                Self.log("字幕：已接入内封图形字幕轨 #\(index)（\(dec.codecName)）")
            } else {
                let fonts = src.embeddedFonts()
                renderer = AssSubtitleRenderer(codecPrivate: Data(dec.codecPrivate),
                                               fontDirectories: [],
                                               embeddedFonts: fonts)
                Self.log("字幕：已接入内封文本字幕轨 #\(index)（\(dec.codecName) · "
                         + "\(dec.codecPrivate.count) 字节样式表）"
                         + (fonts.isEmpty ? "" : " · 内嵌字体 \(fonts.count) 份"))
            }

            subtitleDecoder = dec
            subtitleRenderer = renderer
        } catch {
            Self.log("字幕：解码器建立失败 — \(error.localizedDescription)")
        }
    }

    private func applySubtitleRequest(_ req: SubtitleRequest) {
        guard let src = source else { return }

        switch req {
        case .internalTrack(let index):
            src.setSubtitleStream(index)
            stateLock.lock(); _selectedSubtitleStreamIndex = index; stateLock.unlock()
            setExternalSubtitleName(nil)

            guard index >= 0, let par = src.codecParameters(at: index) else {
                subtitleDecoder?.close()
                subtitleDecoder = nil
                subtitleRenderer = nil
                Self.log("字幕：已关闭")
                return
            }
            attachInternalTrack(index: index, parameters: par, source: src)

            // 关键一步：让 demuxer 回到当前播放位置重读一遍。
            //
            // 为什么非做不可：demuxer 的读位置**领先于**播放位置（队列在预读）。
            // 不回头的话，新轨的第一批字幕包都是「未来」的 —— 字幕会提前跳出来；
            // 而此刻正在显示的那条（它的包早就读过去了）则再也不会出现。
            // 代价是视频/音频也跟着重新对齐一次，与用户手拖进度条走的是同一条路径
            //（已有实测 rc=0），值这个代 cost。
            applySeek(currentTime)

        case .externalFile(let url):
            loadExternalSubtitleNow(url, source: src)
        }
    }

    private func loadExternalSubtitleNow(_ url: URL, source src: MediaFileSource) {
        guard let raw = try? Data(contentsOf: url) else {
            Self.log("字幕：读不到外挂文件 \(url.path)")
            return
        }
        guard let assBytes = SubtitleFormat.toASS(data: raw, path: url.path),
              let script = String(bytes: assBytes, encoding: .utf8) else {
            Self.log("字幕：外挂格式不支持或解析失败 — \(url.lastPathComponent)")
            return
        }

        let renderer = AssSubtitleRenderer(script: script,
                                           fontDirectories: [],
                                           embeddedFonts: src.embeddedFonts())
        guard renderer.isAvailable else {
            Self.log("字幕：外挂渲染器建立失败")
            return
        }
        // 外挂 track 自带全部事件，不需要 seek 重读包 —— 直接换掉渲染器即可。
        // 但要把内封解码器停掉，否则后续字幕包会继续往已经被丢弃的旧 track 里灌。
        subtitleDecoder?.close()
        subtitleDecoder = nil
        subtitleRenderer = renderer
        setExternalSubtitleName(url.lastPathComponent)
        stateLock.lock(); _selectedSubtitleStreamIndex = -1; stateLock.unlock()
        Self.log("字幕：已加载外挂 \(url.lastPathComponent) — \(renderer.debugSummary())")
    }

    /// 解一个字幕包并喂给渲染器。解封装线程调用。
    private func ingestSubtitlePacket(_ packet: UnsafeMutablePointer<AVPacket>,
                                      source src: MediaFileSource) {
        guard let dec = subtitleDecoder, let renderer = subtitleRenderer else { return }

        if let bitmapRenderer = renderer as? BitmapSubtitleRenderer {
            if let decoded = dec.decodeBitmap(packet: packet) {
                bitmapRenderer.add(decoded: decoded, canvasSize: dec.subtitleCanvasSize)
            }
            return
        }

        if let assRenderer = renderer as? AssSubtitleRenderer {
            let events = dec.decode(packet: packet)
            guard !events.isEmpty else { return }
            for event in events {
                if event.duration <= 0 {
                    Self.log("字幕：事件时长 <= 0（\(event.start)s）—— libass 不会渲染这条")
                }
                assRenderer.processASSChunk(
                    data: Data(event.line.utf8),
                    startMs: Int64((event.start * 1000).rounded()),
                    durationMs: Int64((max(event.duration, 0) * 1000).rounded()))
            }
        }
    }

    // MARK: 外挂字幕名（跨线程，用 subtitleLock 保护）

    private var _externalSubtitleName: String?

    var externalSubtitleName: String? {
        subtitleLock.lock(); defer { subtitleLock.unlock() }
        return _externalSubtitleName
    }

    private func setExternalSubtitleName(_ name: String?) {
        subtitleLock.lock(); defer { subtitleLock.unlock() }
        _externalSubtitleName = name
    }

    // MARK: - 状态同步

    /// 播放期间持有系统「用户活跃」断言，防止系统闲置休眠与显示器休眠。
    /// 生命周期：进入 .playing 持有，离开（暂停/停止/结束/释放）即释放。
    private final class KeepAwakeAssertion {
        private var activity: NSObjectProtocol?

        func begin(reason: String) {
            guard activity == nil else { return }
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                reason: reason)
            PlaybackEngine.log("保活：已持有电源断言（\(reason)）")
        }

        func end() {
            guard let a = activity else { return }
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
            PlaybackEngine.log("保活：已释放电源断言")
        }

        deinit { end() }
    }

    private let keepAwake = KeepAwakeAssertion()

    private func setState(_ new: PlaybackState) {
        stateLock.lock()
        if _state == new { stateLock.unlock(); return }
        Self.log("状态变迁: \(_state) -> \(new)")
        _state = new
        stateLock.unlock()
        // 保活跟随播放状态：只有真正在播才阻止休眠。
        if new == .playing {
            keepAwake.begin(reason: "MacrifePlayer 播放中")
        } else {
            keepAwake.end()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.playbackEngine(self, didChange: new)
        }
    }

    private func startTicker() {
        if Thread.isMainThread {
            startTickerOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.startTickerOnMain()
            }
        }
    }

    private func startTickerOnMain() {
        guard !isStopping else { return }
        stopTickerOnMain()
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func stopTicker() {
        if Thread.isMainThread {
            stopTickerOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.stopTickerOnMain()
            }
        }
    }

    private func stopTickerOnMain() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        guard !isStopping else { return }
        delegate?.playbackEngine(self, didUpdateTime: currentTime, duration: duration)
        applyScriptedSeekIfRequested()
        applyScriptedSeekLoopIfRequested()
        memoryTraceIfEnabled()
        cpuTraceIfEnabled()
        checkEndOfStream()
        audioWatchdog()
        resumeStallWatchdog()
        applyEOSReplaySelfTestIfRequested()
        applyPauseSelfTestIfRequested()
        traceIfEnabled()
    }

    /// dev-only：`MP_CPUSEC=3` 每 3 秒打一行**进程 CPU 占用**。
    ///
    /// 为什么值得单独留一条：性能面板的 CPU 只有面板可见时才采样
    ///（`StatsPanelView.startTimer` 驱动 `sampler.sample`），而验收脚本里面板默认隐藏 ——
    /// `MP_DUMP_STATS` 打出来的「资源 CPU」永远是 0.0%（首采无基准）。
    /// 而排查卡顿最关键的那一列数字恰好就是它。
    ///
    /// 采样器与面板共用 `SystemMetricsSampler`（getrusage 差分），口径完全一致；
    /// 只是节拍由环境变量给，不依赖任何 UI 状态。
    private let cpuSampler = SystemMetricsSampler()
    private var cpuTraceLast: TimeInterval = 0
    private func cpuTraceIfEnabled() {
        guard let raw = ProcessInfo.processInfo.environment["MP_CPUSEC"],
              let secs = Double(raw), secs > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard cpuTraceLast > 0 else {
            // 第一次只建立基准 —— 没有前一个时刻，百分比算不出来。
            cpuTraceLast = now
            _ = cpuSampler.sample()
            return
        }
        guard now - cpuTraceLast >= secs else { return }
        cpuTraceLast = now
        let m = cpuSampler.sample()
        statsLock.lock(); let shown = presentedFrames; statsLock.unlock()
        NSLog("[CPU] %.1f%% | RSS %.0f MB | 足迹 %.0f MB | 上屏 %d | 时钟 %.2fs",
              m.cpuPercent, m.memoryMB, m.footprintMB, shown, currentTime)
    }

    /// dev-only：`MP_MEMSEC=5` 每 5 秒打一行足迹 + 池遥测。
    ///
    /// 独立于 RIFE60 那行：那条是「每 200 个调度项」触发，seek 风暴期间调度
    /// 项会停摆，恰恰最需要看内存的时候它不打了。内存排查要的是稳定节拍。
    private var memTraceLast: TimeInterval = 0
    private func memoryTraceIfEnabled() {
        guard let raw = ProcessInfo.processInfo.environment["MP_MEMSEC"],
              let secs = Double(raw), secs > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if memTraceLast == 0 { memTraceLast = now; return }
        guard now - memTraceLast >= secs else { return }
        memTraceLast = now
        // 「已上屏」是这个采样行里最重要的一列：MTKView 的 draw 由显示链路驱动，
        // 窗口被遮挡 / 屏幕休眠时它会直接停摆，而主线程照活 —— 于是视频包队列
        // 满、帧队列满、插帧计数冻结，看上去像「内存泄漏 → 卡死」，实际是
        // **没人拉帧**。没有这一列就只能靠猜（这条就是这么来的）。
        statsLock.lock(); let presented = presentedFrames; statsLock.unlock()
        NSLog("[MEM] 足迹 %.0f MB | RSS %.0f MB | 压缩 %.0f MB | 帧队列 %d 视频包 %d"
              + " | 上屏 %d 插帧 %d | %@",
              MemoryFootprint.currentMB(), MemoryFootprint.residentMB(),
              MemoryFootprint.compressedMB(),
              frameQueue.count, videoPacketQueue.count,
              presented, coreMLInterpolator.totalInterpolatedFrames,
              coreMLInterpolator.poolStatsText())
    }

    /// dev-only：`MP_SEEK_LOOP=2` 每 2 秒跳一次（目标在全片里来回跳）。
    ///
    /// 为什么需要它：用户报「拖多几次进度条或者放久了会卡死」，而脚本化入口
    /// MP_SEEK_TEST 只跳一次 —— 一次看不出累积效应。这是复现「拖进度条风暴」
    /// 的可重复手段，配合 MP_MEMSEC 就能把内存曲线和 seek 次数对上。
    private var seekLoopLast: TimeInterval = 0
    private var seekLoopIndex = 0
    private func applyScriptedSeekLoopIfRequested() {
        guard let raw = ProcessInfo.processInfo.environment["MP_SEEK_LOOP"],
              let interval = Double(raw), interval > 0 else { return }
        guard state == .playing, duration > 5 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if seekLoopLast == 0 { seekLoopLast = now; return }
        guard now - seekLoopLast >= interval else { return }
        seekLoopLast = now
        let span = max(1.0, duration - 4.0)
        let bases: [Double] = [0.12, 0.35, 0.62, 0.28, 0.8, 0.45, 0.05, 0.7]
        let frac = bases[seekLoopIndex % bases.count]
        seekLoopIndex += 1
        let target = min(max(1.0, span * frac), span)
        Self.log("dev: 循环跳转 #\(seekLoopIndex) → \(String(format: "%.1f", target))s")
        seek(to: target)
    }

    /// dev-only：`MP_SEEK_TEST=5` 时，在播放 1.5 秒后自动跳到第 5 秒一次。
    ///
    /// 为什么要这个开关：seek 是整条链路上唯一需要「冻结管线 → 动三个 context
    /// → 重建音频锚点」的操作，也是最容易写坏的一处（竞态、代际号、时钟锚点）。
    /// 光靠手拖进度条没法复现，留个可复现的入口。
    private func applyScriptedSeekIfRequested() {
        guard !scriptedSeekDone else { return }
        guard state == .playing, currentTime > 1.5 else { return }
        guard let raw = ProcessInfo.processInfo.environment["MP_SEEK_TEST"],
              let target = Double(raw), target > 0 else {
            scriptedSeekDone = true
            return
        }
        scriptedSeekDone = true
        Self.log("dev: 脚本化跳转到 \(target)s")
        seek(to: target)
    }

    /// dev-only：`MP_EOS_TEST=1` 端到端自检「放完之后还能不能再播一次」。
    ///
    /// 为什么要它：用户报「每次放完影片都会卡住，拉进度条拉不了，也不能点击
    /// 播放再放一次」。这三件事其实是同一个状态机死路，光看代码容易只修一半。
    /// 脚本化跑一遍才能证明「放完 → 点播放 → 真的从头动了」。
    ///
    /// 三个阶段的判定：
    ///   A 等片尾：state 变成 .ended，记下已上屏帧数
    ///   B 静置 2s：上屏帧数**不再增长**（证明确实停住了，这是症状本身）
    ///   C 调 play() 再等 4s：上屏帧数重新增长，且时钟回到片头附近
    /// C 通过才算修复；任一阶段不成立会打出 FAIL 与当时的读数。
    private var eosTestStage = 0
    private var eosTestAt: TimeInterval = 0
    private var eosTestFrames = 0
    private var eosTestPresentedFrames = 0
    private func applyEOSReplaySelfTestIfRequested() {
        guard ProcessInfo.processInfo.environment["MP_EOS_TEST"] != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Buffered files may already be fully decoded while paused. Prefer
        // presented-frame progress; retain the no-window decoder diagnostic.
        statsLock.lock(); let decoded = decodedVideoFrames; let shown = presentedFrames; statsLock.unlock()

        switch eosTestStage {
        case 0:  // A 等片尾
            guard state == .ended else { return }
            eosTestStage = 1; eosTestAt = now
            Self.log("[EOS自检] A 已到片尾（已解码 \(decoded) 帧），静置 2s")

        case 1:  // B 结束态直接拖进度条 —— 用户报的第一个症状
            guard now - eosTestAt >= 2 else { return }
            eosTestStage = 2; eosTestAt = now
            eosTestSeekTarget = duration * 0.3
            seek(to: eosTestSeekTarget)
            Self.log(String(format: "[EOS自检] B 结束态拖到 %.2fs，等 3s 看跟不跟得到",
                            eosTestSeekTarget))
        case 2:
            guard now - eosTestAt >= 3 else { return }
            let arrived = abs(currentTime - eosTestSeekTarget) < 1.5
            Self.log("[EOS自检] 拖动结果：\(arrived ? "PASS" : "FAIL")"
                     + String(format: " — 目标 %.2fs，实际 %.2fs，状态 %@",
                              eosTestSeekTarget, currentTime, String(describing: state)))
            // C 点播放重播 —— 用户报的第二个症状
            eosTestStage = 3; eosTestAt = now; eosTestFrames = decoded
            eosTestPresentedFrames = shown
            play()
            Self.log("[EOS自检] C 已调用 play()，等 4s 看是否真的从头重播")
        case 3:
            guard now - eosTestAt >= 4 else { return }
            let grew = shown > eosTestPresentedFrames + 5
                || (shown == 0 && decoded > eosTestFrames + 5)
            let rewound = currentTime < max(1.0, duration * 0.8)
            Self.log("[EOS自检] 重播结果：\(grew && rewound ? "PASS" : "FAIL")"
                     + " — 已解码 \(eosTestFrames) → \(decoded)"
                     + "，已上屏 \(eosTestPresentedFrames) → \(shown)"
                     + String(format: "，时钟 %.2fs / 全长 %.2fs，状态 %@",
                              currentTime, duration, String(describing: state)))
            eosTestStage = 4
        default:
            break
        }
    }
    private var eosTestSeekTarget: Double = 0

    /// dev-only：`MP_PAUSE_TEST="2:8:6"` —— 「播 2s → 暂停 8s → 恢复，观察 6s」。
    ///
    /// 为什么要它：用户报「暂停太久之后点播放没反应，画面和进度条都冻住」。
    /// 这条链路唯一的失败点是「audioOutput.play() 到底有没有被真的调用」——
    /// 只要 player 还在 paused，`renderedSeconds()` 就返回 nil，`AVSyncClock.currentTime()`
    /// 就退化成冻结值 lastTime，渲染侧 `candidate.pts <= now + tol` 永不成立，
    /// 画面、进度条、解码线程会一起停（队列灌满 → demux 阻塞），表现为彻底卡死。
    /// 光看代码分不清是「没调用 play」还是「调用了但没生效」，必须把三个读数打出来。
    ///
    /// 判定：C→D 期间上屏帧数增长 ≥ 5 且时钟前进 ≥ 0.5s 才算 PASS。
    private var pauseTestStage = 0
    private var pauseTestAt: TimeInterval = 0
    private var pauseTestFrames = 0
    private var pauseTestClock = 0.0
    private var pauseTestConfigInjected = false
    private func applyPauseSelfTestIfRequested() {
        guard let raw = ProcessInfo.processInfo.environment["MP_PAUSE_TEST"] else { return }
        let args = raw.split(separator: ":").compactMap { Double($0) }
        guard args.count >= 3 else { return }
        let (pauseAt, pauseFor, watchFor) = (args[0], args[1], args[2])
        let now = ProcessInfo.processInfo.systemUptime

        func readings() -> String {
            statsLock.lock(); let shown = presentedFrames; statsLock.unlock()
            return "上屏 \(shown) | 时钟 " + String(format: "%.2f", currentTime)
                 + String(format: " | 音频排到 %.2f", clock.scheduledAudioEnd)
                 + " | 队列 帧\(frameQueue.count)/视频\(videoPacketQueue.count)/音频\(audioPacketQueue.count)"
                 + " | wantPlaying \(isWantPlaying) | " + String(describing: state)
                 + " | 音频[" + (audioOutput?.debugStateText ?? "无") + "]"
        }

        switch pauseTestStage {
        case 0:
            guard state == .playing, currentTime >= pauseAt else { return }
            pauseTestStage = 1; pauseTestAt = now
            Self.log("[暂停自检] A 暂停（已播 \(String(format: "%.2f", currentTime))s）")
            pause()

        case 1:
            // dev-only：注入一次「暂停期间系统换了音频设备 / 蓝牙耳机休眠」触发的
            // AVAudioEngineConfigurationChange。真人场景里这个事件与「暂停很久」
            // 高度相关（耳机闲置断连、合盖唤醒、输出设备切走），但没法脚本化复现。
            if ProcessInfo.processInfo.environment["MP_PAUSE_CFGCHANGE"] != nil,
               now - pauseTestAt >= 1.0, !pauseTestConfigInjected {
                pauseTestConfigInjected = true
                Self.log("[暂停自检] 注入一次音频配置变更（模拟设备切换/耳机休眠）")
                audioOutput?.handleConfigurationChange()
                Self.log("[暂停自检] 注入后：" + readings())
            }
            guard now - pauseTestAt >= pauseFor else { return }
            pauseTestStage = 2; pauseTestAt = now
            statsLock.lock(); pauseTestFrames = presentedFrames; statsLock.unlock()
            pauseTestClock = currentTime
            Self.log("[暂停自检] B 暂停 \(String(format: "%.1f", pauseFor))s 结束，恢复前：" + readings())
            play()
            Self.log("[暂停自检] C 已调用 play()：" + readings())

        case 2:
            guard now - pauseTestAt >= watchFor else { return }
            pauseTestStage = 3
            statsLock.lock(); let shown = presentedFrames; statsLock.unlock()
            let grew = shown > pauseTestFrames + 5
            let clocked = currentTime > pauseTestClock + 0.5
            Self.log("[暂停自检] D 恢复结果：\(grew && clocked ? "PASS" : "FAIL")"
                     + " — 上屏 \(pauseTestFrames)→\(shown)"
                     + String(format: "，时钟 %.2f→%.2f", pauseTestClock, currentTime))
            Self.log("[暂停自检] D 结束态：" + readings())

        default:
            break
        }
    }

    /// dev-only 管线追踪：`MP_TRACE=1` 打开，每秒打一行。
    ///
    /// 播放器的问题几乎都是「某一环卡住了」，而单看状态机看不出来是哪一环。
    /// 把三条件队列长度 + 音频已排队时间 + 末帧 pts 一次打出来，
    /// 卡在哪一眼就能定位（这是被「只上屏首帧」折腾过一次之后的教训）。
    private func traceIfEnabled() {
        guard Self.traceEnabled else { return }
        frameLock.lock()
        let pendingPTS = pendingFrame?.pts ?? -1
        let lastPTS = lastPresentedPTS
        frameLock.unlock()

        Self.log(String(format:
            "t=%.2f | 帧队列 %d(待显示 %.2f) | 视频包 %d | 音频包 %d | 音频排到 %.2f | 末帧 %.2f | 音频输出 %@ | EOF %@ 冲刷 v/a=%@/%@ | %@",
            currentTime,
            frameQueue.count, pendingPTS,
            videoPacketQueue.count,
            audioPacketQueue.count,
            clock.scheduledAudioEnd,
            lastPTS,
            audioOutput == nil ? "无" : "有",
            isEOF ? "是" : "否",
            isVideoDrained ? "是" : "否", isAudioDrained ? "是" : "否",
            String(describing: state)))
    }

    private static let traceEnabled =
        DevFlag.on("MP_TRACE", "--trace")

    /// dev-only：暂停恢复自检期间的唤醒链路诊断（`MP_PAUSE_TEST` 存在时打开）。
    /// 要回答的只有一个问题：恢复播放时到底是谁把 AVAudioPlayerNode 重新拉起来的，
    /// 或者——谁都没拉。三条候选路径（play / scheduleAudio / pushOutputs）各打一行。
    static let pauseDiagEnabled =
        ProcessInfo.processInfo.environment["MP_PAUSE_TEST"] != nil

    /// 只在 MP_TRACE=1 时输出的追踪行（dev-only）。
    static func trace(_ message: String) {
        guard traceEnabled else { return }
        log(message)
    }

    /// 上屏计数与「上次看到它在涨」的时刻，用于识别渲染停摆（见 checkEndOfStream）。
    private var eosStallFrames = -1
    private var eosStallSince: TimeInterval = 0

    private func resetEOSStallWatch() {
        eosStallFrames = -1
        eosStallSince = 0
    }

    private func checkEndOfStream() {
        guard state == .playing else { return }
        // 必须等「读完了 + 解码线程把自己的队列消费完并冲刷了」才算放完。
        // 只看 eofReached 会得出「文件才读了一半就播完了」的错误结论。
        guard isEOF else { resetEOSStallWatch(); return }
        // Model warmup/refill is intentional, including very short files whose
        // entire duration fits inside the old 0.5s end-of-stream tolerance.
        guard fileAudioMayStart else { resetEOSStallWatch(); return }

        // ── 渲染停摆兜底 ──────────────────────────────────────────────
        //
        // 正常判定链的最后一步是「渲染线程把帧队列拉空」，而这一步发生在
        // MTKView 的 draw 里。窗口被遮挡 / 最小化 / 屏幕休眠 / 显示链路停摆时
        // draw 根本不来，于是：
        //     帧队列满 → 解码线程阻塞在 push → 拿不到 .endOfStream
        //     → videoDrained 永远 false → 状态机永远停在 playing
        // 用户看到的就是「放完影片就卡住」，而且因为队列是满的，连 seek 都拖不动
        //（applySeek 的 freezeAndWait 会等死在持门的解码线程上）。
        //
        // 判据取两个条件的**合取**，缺一不可，避免误杀正常播放：
        //   1. 时钟已经走到片尾（声音/墙钟都到头了，没内容可放了）
        //   2. 上屏计数连续 2.5s 没再变（确实没人在拉帧）
        statsLock.lock(); let presentedNow = presentedFrames; statsLock.unlock()
        let wall = Date().timeIntervalSinceReferenceDate
        if presentedNow != eosStallFrames {
            eosStallFrames = presentedNow
            eosStallSince = wall
        }
        let timeDone = duration <= 0 || currentTime >= duration - 0.5
        if timeDone, eosStallSince > 0, wall - eosStallSince >= 2.5 {
            Self.log("结束判定（渲染停摆兜底）：上屏停在 \(presentedNow) 帧已达 "
                     + String(format: "%.1fs，时钟 %.2f/%.2f — 按放完处理",
                              wall - eosStallSince, currentTime, duration))
            finishPlayback()
            return
        }

        if hasVideo && !isVideoDrained { return }
        if hasAudio && !isAudioDrained { return }
        // RIFE worker 可能还压着几对源帧没推理完 —— 不等它就会提前结束
        guard rifeInputQueue.isEmpty else { return }
        guard fileInputQueue.isEmpty, rifeReorder.inflight == 0 else { return }
        guard frameQueue.isEmpty else { return }
        Self.log("checkEndOfStream 命中：eof=\(isEOF) 视频排空=\(isVideoDrained) 音频排空=\(isAudioDrained)"
                 + " 帧队列=\(frameQueue.count) 在途=\(rifeReorder.inflight) 输入=\(rifeInputQueue.count)")
        frameLock.lock()
        let pending = pendingFrame
        frameLock.unlock()
        guard pending == nil else { return }
        guard lastPresentedPTS >= 0 else { return }

        // 时钟追上了最后一帧，并且音频也放完了。
        //
        // 这里不能写成「currentTime > 末帧 + 0.3」——音频时钟被
        // AVSyncClock 夹在「已排队音频的末端」上（underrun 保护），
        // 播到结尾时它恰好停在 scheduledAudioEnd，往前挪不动，
        // 于是永远差那么零点几秒。判断"放完"要看两个终点的**汇合**：
        //   画面终点 = 最后一帧 pts
        //   声音终点 = 已排队音频末端
        let pictureDone = currentTime >= lastPresentedPTS - 0.02
        let audioDone = !hasAudio || currentTime >= clock.scheduledAudioEnd - 0.05
        guard pictureDone, audioDone else { return }

        // 片子放完了
        frameLock.lock(); let endPTS = lastPresentedPTS; frameLock.unlock()
        finishPlayback(endPTS: endPTS)
    }

    /// 收尾动作：停音频、停时钟、清帧队列、切 .ended。
    ///
    /// 「清帧队列」这一步不能省：停摆路径下队列是**满的**，而解码线程正
    /// 阻塞在它的 push 上。不清掉，下一次 applySeek 的 freezeAndWait 就
    /// 等不到这趟解码结束（用户侧表现为「进度条彻底拖不动」）。
    private func finishPlayback(endPTS: Double? = nil) {
        stateLock.lock(); wantPlaying = false; stateLock.unlock()
        audioOutput?.pause()
        clock.pause()
        frameQueue.flush()
        frameLock.lock(); pendingFrame = nil; frameLock.unlock()
        resetEOSStallWatch()
        if let pts = endPTS {
            Self.log("播放结束，末帧 \(String(format: "%.3f", pts))s / 时长 \(String(format: "%.3f", duration))s")
        }
        setState(.ended)
    }

    /// 音轨存在但迟迟没有任何 PCM 排进播放器（不支持的编码、解码器异常等）：
    /// 3 秒后放弃音频时钟，改走墙上时钟，别把画面一起冻住。
    private func audioWatchdog() {
        guard clock.hasAudio, state == .playing else {
            audioStallWatchdogStart = 0
            return
        }
        if clock.scheduledAudioEnd > 0.05 {
            audioStallWatchdogStart = 0
            return
        }
        if audioStallWatchdogStart == 0 {
            audioStallWatchdogStart = Date().timeIntervalSinceReferenceDate
            return
        }
        if Date().timeIntervalSinceReferenceDate - audioStallWatchdogStart > 3 {
            clock.hasAudio = false
            audioStallWatchdogStart = 0
        }
    }

    // MARK: - 恢复播放兜底

    private var resumeStallSince: TimeInterval = 0
    private var resumeStallClock = -1.0
    private var resumeRecoveryStage = 0

    /// 「已进入播放态但时钟一动不动」的兜底网。
    ///
    /// 为什么必须有它：音频是主时钟，而「音频节点没在真渲染」的唯一表现就是
    /// `renderedSeconds()` 返回 nil —— 此时 `AVSyncClock.currentTime()` 冻结在 lastTime，
    /// 渲染侧的上屏条件是 `candidate.pts <= now + tol`，时钟不动就永远不成立。
    /// 于是画面、进度条、解码线程（帧队列灌满 → demux 阻塞）会一起停死：
    /// 用户看到的就是「暂停太久回来点播放，一点反应都没有」。
    ///
    /// 现有代码里所有起播动作都是**一次性**的（play / scheduleAudio / pushOutputs
    /// 各试一次，失败就再没人管），所以必须有一条按「时钟有没有推进」判定的兜底。
    /// 三层递进，前一层无效才升级：
    ///   1. >1.5s → 再 play 一次（引擎活着、只是节点没跑）
    ///   2. >3.0s → 整条重建音频栈（引擎假活 / 设备切换后底层已停）
    ///   3. >6.0s → 放弃音频时钟回落墙上时钟（宁可暂时无声，也不能画面冻死）
    private func resumeStallWatchdog() {
        // dev-only 反向开关：`MP_NO_RESUME_GUARD=1` 关掉兜底，用来复现「修复前」的
        // 永久冻结（画面冻住、进度条不动、点播放毫无反应），验证兜底确实是它在兜。
        if ProcessInfo.processInfo.environment["MP_NO_RESUME_GUARD"] != nil { return }
        guard state == .playing, clock.hasAudio, !isCaptureMode, fileAudioMayStart else {
            resumeStallSince = 0
            resumeStallClock = -1
            resumeRecoveryStage = 0
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        let t = currentTime

        if abs(t - resumeStallClock) > 0.001 {
            resumeStallClock = t
            resumeStallSince = now
            if resumeRecoveryStage > 0 {
                Self.log("恢复兜底成功：时钟已重新推进（阶段 \(resumeRecoveryStage) → "
                         + String(format: "%.2f", t) + "s）")
            }
            resumeRecoveryStage = 0
            return
        }
        if resumeStallSince == 0 { resumeStallSince = now; return }

        let stalled = now - resumeStallSince
        switch resumeRecoveryStage {
        case 0 where stalled > 1.5:
            resumeRecoveryStage = 1
            Self.log("时钟停滞 " + String(format: "%.1f", stalled) + "s，补一次音频起播 — "
                     + (audioOutput?.debugStateText ?? "无"))
            // 没有已排入 buffer 时不能 play()：AVAudioPlayerNode 在空队列上起播
            // 会让 playerTime 空转狂奔（实测 1.6s 跑出 11.4s），把音频主时钟直接带飞，
            // 随后被 scheduledAudioEnd 夹住冻结 —— 兜底反而制造了停滞。
            anchorLock.lock()
            let hasBuffers = audioBuffersScheduled
            anchorLock.unlock()
            if hasBuffers { audioOutput?.play() }
        case 1 where stalled > 3.0:
            resumeRecoveryStage = 2
            Self.log("时钟停滞 " + String(format: "%.1f", stalled) + "s，强制重建音频栈")
            audioOutput?.restartForResume()
        case 2 where stalled > 6.0:
            resumeRecoveryStage = 3
            // 先抓冻结值再切：`reset` 会把墙钟锚点钉在这个值上，
            // 否则 currentTime() 会按「打开时的 0」重算，画面直接跳回片头。
            let frozen = t
            clock.hasAudio = false
            clock.reset(to: frozen)
            clock.start()
            Self.log("时钟停滞 " + String(format: "%.1f", stalled) + "s，放弃音频时钟改走墙钟"
                     + String(format: "（锚定 %.2fs）", frozen))
        default:
            break
        }
    }

    // MARK: - 小工具

    private var isStopping: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return stopRequested
    }

    private var isEOF: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return eofReached
    }

    private var isVideoDrained: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return videoDrained
    }

    private var isAudioDrained: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return audioDrained
    }

    private var isWantPlaying: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return wantPlaying
    }

    private func currentGeneration() -> Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return generation
    }

    private var currentMinValidPTS: Double {
        stateLock.lock(); defer { stateLock.unlock() }
        return minValidPTS
    }

    private func takeSeekRequest() -> Double? {
        stateLock.lock(); defer { stateLock.unlock() }
        let v = seekRequested
        if v != nil { isApplyingFileSeek = true }
        seekRequested = nil
        return v
    }

    // MARK: - 性能监看快照（Phase 2 增补）

    /// 给 Tab 监看面板用的一次性读数。
    ///
    /// 主线程调用；内部只做「锁一下取几个数」，不做任何可能阻塞的事
    /// （比如不去 wait 队列，只读它们的 `count`）。
    func snapshotCounters() -> PlaybackCounters {
        var c = PlaybackCounters()

        statsLock.lock()
        c.decodedVideoFrames = decodedVideoFrames
        c.presentedFrames = presentedFrames
        c.droppedFrames = droppedFrames
        statsLock.unlock()

        c.queues.videoPacket = videoPacketQueue.count
        c.queues.videoPacketCapacity = 200
        c.queues.audioPacket = audioPacketQueue.count
        c.queues.audioPacketCapacity = 128
        c.queues.frame = frameQueue.count
        c.queues.frameCapacity = captureOutputCapacity

        let s = pipelineSettings
        let target = s.interpolationTargetFrameRate(source: interpolationSourceFPS)
        c.interpolationSourceFPS = interpolationSourceFPS
        c.interpolationTargetFPS = target
        c.rifeActive = s.rifeRateMode != .off
            && CaptureLatencyPolicy.requiresInterpolation(sourceFPS: interpolationSourceFPS, targetFPS: target)
        let appleStats = nativeInterpolationSnapshot(for: s.interpolationBackend)
        if s.interpolationBackend != .rifeCoreML {
            c.rifeInterpolatedFrames = appleStats.frames
                + (appleStats.active ? 0 : coreMLInterpolator.totalInterpolatedFrames)
            c.rifeStatusText = appleStats.status
            if !appleStats.active, coreMLInterpolator.totalInterpolatedFrames > 0 {
                c.rifeStatusText += " · " + coreMLInterpolator.activeStateText
            }
        } else if coreMLInterpolator.totalInterpolatedFrames > 0 || !coreMLInterpolator.activeStateText.contains("加载") {
            c.rifeInterpolatedFrames = coreMLInterpolator.totalInterpolatedFrames
            c.rifeStatusText = coreMLInterpolator.activeStateText
        } else {
            c.rifeInterpolatedFrames = rifeEngine.totalInterpolatedFrames
            c.rifeStatusText = rifeEngine.activeStateText
        }
        c.metalFXActive = (s.metalFX != .off)
        c.metalFXStatusText = (s.metalFX == .spatial) ? "MetalFX 空间上采样 (已启用)" : "MetalFX 关闭"

        c.audioScheduledEnd = clock.scheduledAudioEnd
        frameLock.lock()
        c.lastPresentedPTS = lastPresentedPTS
        if isCaptureMode {
            let measurement = captureLatencyTracker.snapshot(hostTime: CACurrentMediaTime())
            c.captureDisplay = captureDisplay
            c.captureSelectionLatencyMS = measurement.selectedMS
            c.capturePipelineLatencyMS = measurement.heldFrameAgeMS
            c.captureLatencyP50MS = measurement.p50MS
            c.captureLatencyP95MS = measurement.p95MS
        }
        frameLock.unlock()
        if isCaptureMode {
            c.captureProcessingDepth = "待处理 \(captureFrameQueue.count) · AI输入 \(rifeInputQueue.count) · 在途 \(rifeReorder.inflight)对"
            frameLock.lock(); let waits = captureInputWaitSamples.sorted(); frameLock.unlock()
            if !waits.isEmpty {
                c.captureProcessingDepth += String(format: " · 输入等待 P50/P95 %.1f/%.1f ms",
                    waits[waits.count / 2], waits[Int(Double(waits.count - 1) * 0.95)])
            }
        }
        c.currentTime = clock.currentTime()
        c.isPlaying = isPlaying
        c.usesAudioClock = clock.hasAudio
        switch state {
        case .idle:                c.stateText = "空闲"
        case .opening:             c.stateText = "打开中"
        case .playing:             c.stateText = "播放中"
        case .paused:              c.stateText = "已暂停"
        case .ended:               c.stateText = "播放结束"
        case .failed(let message): c.stateText = "失败 — \(message)"
        }
        if !isCaptureMode, c.rifeActive {
            frameLock.lock()
            let buffering = fileBuffer.isBuffering
            let refills = fileBuffer.rebufferCount
            frameLock.unlock()
            let policy = fileBufferPolicy
            c.isFileBuffering = buffering
            c.fileBufferFrames = frameQueue.count
            c.fileBufferCapacity = policy.capacity
            c.fileRebufferCount = refills
            c.rifeStatusText += " · 缓存 \(frameQueue.count)/\(policy.capacity)帧 · 回填\(refills)次"
            if buffering, isWantPlaying { c.stateText = "视频预缓冲 \(frameQueue.count) 帧（最多 \(policy.readyFrames) 帧后同步播放）" }
        }
        c.isHardwareDecode = videoDecoder?.isHardwareAccelerated ?? false
        c.videoDecoderName = videoDecoder?.codecName ?? ""
        c.captureDeliveredFPS = captureDeliveredFPS
        c.captureColorInfo = captureColorInfo
        return c
    }

    private func noteDecodedFrames(_ count: Int) {
        guard count > 0 else { return }
        statsLock.lock(); decodedVideoFrames += count; statsLock.unlock()
    }

    private func notePresentedFrame() {
        statsLock.lock(); presentedFrames += 1; statsLock.unlock()
    }

    private func noteDroppedFrame(count: Int) {
        guard count > 0 else { return }
        statsLock.lock(); droppedFrames += count; statsLock.unlock()
    }

    private func resetStats() {
        statsLock.lock()
        decodedVideoFrames = 0
        presentedFrames = 0
        droppedFrames = 0
        didLogHDRToneMap = false
        statsLock.unlock()
        // 上屏计数归零了，停摆看门狗也得跟着重置，
        // 否则它会拿旧计数当基准，把新的一次开播误判成「早就停了」。
        resetEOSStallWatch()
    }

    // MARK: - 采集卡输入
    /// 只接受设备明确支持的精确帧时长。
    ///
    /// 给 `activeVideoMin/MaxFrameDuration` 传不支持的值，CoreMediaIO 会抛
    /// NSInvalidArgumentException —— Swift 抓不到 ObjC 异常，结果是 SIGABRT 闪退。
    /// 所以设置前必须先拿 activeFormat 的 supported ranges 对一遍。
    private static func isFrameDurationSupported(_ dur: CMTime, by format: AVCaptureDevice.Format) -> Bool {
        format.videoSupportedFrameRateRanges.contains {
            CMTimeCompare($0.minFrameDuration, dur) == 0 || CMTimeCompare($0.maxFrameDuration, dur) == 0
        }
    }

    /// 把 CMTime 帧时长读成「xx.xx fps」便于日志核对。
    private static func fpsText(_ t: CMTime) -> String {
        guard t.isValid, t.value > 0, t.timescale > 0 else { return "无效" }
        return String(format: "%.2f fps", Double(t.timescale) / Double(t.value))
    }

    /// 在 `startRunning()` **之后**把帧时长落到设备与输出连接上，并**读回核对**。
    ///
    /// 与 `applyVideoOutputConnectionFrameRate` 对应：真正决定出帧节奏的是
    /// 输出连接的 `videoMin/MaxFrameDuration`，设备属性只是它的一半。
    /// 只写设备属性、且写在启动之前，驱动会在启动时静默覆盖回自己的默认值。
    private func applyCaptureFrameRate(reason: String, device: AVCaptureDevice,
                                       connection: AVCaptureConnection?) {
        guard let dur = pendingCaptureFrameDuration else {
            Self.log("采集卡帧率: 面板未指定（沿用设备默认，目标 \(Int(pendingCaptureFPS)) FPS）")
            return
        }

        // openCapture holds the device configuration lock through startup.
        if Self.isFrameDurationSupported(dur, by: device.activeFormat) {
            device.activeVideoMinFrameDuration = dur
            device.activeVideoMaxFrameDuration = dur
        } else {
            Self.log("采集卡帧率: \(dur.value)/\(dur.timescale) 不在当前规格支持范围，跳过设备侧写入")
        }

        // 2) 输出连接属性（这一步才是真正生效的那一下）
        if let c = connection {
            if c.isVideoMinFrameDurationSupported { c.videoMinFrameDuration = dur }
            if c.isVideoMaxFrameDurationSupported { c.videoMaxFrameDuration = dur }
        }

        // 3) 读回核对：把真实落地的值打出来，而不是只打「我设置了什么」
        let devDur = device.activeVideoMinFrameDuration
        let connDur = connection?.videoMinFrameDuration ?? .invalid
        Self.log(String(format: "采集卡帧率已锁定(%@): 目标 %.2f fps | 设备读回 %@ | 连接读回 %@",
                        reason, pendingCaptureFPS, Self.fpsText(devDur), Self.fpsText(connDur)))
    }

    func openCapture(videoDevice: AVCaptureDevice, audioDevice: AVCaptureDevice?,
                     format: AVCaptureDevice.Format?, fps: Double, frameDuration: CMTime?) throws {
        openLock.lock()
        defer { openLock.unlock() }
        shutdownPipeline()
        PlaybackSettings.shared.selectInput(.captureCard)

        stateLock.lock()
        stopRequested = false
        seekRequested = nil
        wantPlaying = true
        eofReached = false
        videoDrained = false
        audioDrained = false
        generation &+= 1
        minValidPTS = 0
        _state = .playing
        isCaptureMode = true
        captureFPS = fps > 0 ? fps : 60.0
        captureContentFrameRate = captureFPS
        stateLock.unlock()

        frameQueue.reopen()
        captureFrameQueue.reopen()
        rifeInputQueue.reopen()
        rifeJobQueues.forEach { $0.reopen() }
        rifeReorder.reopen()
        frameLock.lock()
        pendingFrame = nil
        lastPresentedPTS = -1
        loggedFirstFrame = false
        audioPrebufferDone = false
        captureTimestampMapper.reset()
        captureClockStarted = false
        capturePlayoutClock.reset()
        lastCaptureProcessedPTS = nil
        captureDeliveryRate = CaptureDeliveryRate()
        captureRateWarned = false
        captureColorDescription = "—"
        capturePixelFormat = nil
        captureBufferSize = .zero
        latestCapturePTS = nil
        latestCaptureHostTime = 0
        captureWarmupPreview = nil
        waitingForFirstCapturePair = true
        captureDisplaySession &+= 1
        captureDisplay = CaptureDisplayMeasurements()
        captureLatencyTracker.reset()
        captureInputWaitSamples.removeAll(keepingCapacity: true)
        captureRepeatedFramesSkipped = 0
        packed422SkipWarned = false
        frameLock.unlock()
        console30Selector.reset()
        resetStats()
        clock.reset(to: 0)
        clock.start()

        let session = AVCaptureSession()
        session.beginConfiguration()

        let vInput = try AVCaptureDeviceInput(device: videoDevice)
        if session.canAddInput(vInput) {
            session.addInput(vInput)
        }

        // Keep the configuration lock through commit/startRunning. Releasing
        // it before startup lets macOS replace a requested 1080p60 UVC mode
        // with its preferred 4K18 format. Unlock only after the session starts.
        try videoDevice.lockForConfiguration()
        defer { videoDevice.unlockForConfiguration() }
        let requestedFormat = format ?? videoDevice.activeFormat
        videoDevice.activeFormat = requestedFormat
        if let duration = frameDuration, Self.isFrameDurationSupported(duration, by: requestedFormat) {
            videoDevice.activeVideoMinFrameDuration = duration
            videoDevice.activeVideoMaxFrameDuration = duration
        }
        let requestedDimensions = CMVideoFormatDescriptionGetDimensions(requestedFormat.formatDescription)
        Self.log("采集请求: \(requestedDimensions.width)×\(requestedDimensions.height) · \(Self.fourCC(CMFormatDescriptionGetMediaSubType(requestedFormat.formatDescription))) · \(fps) fps")

        // 帧时长的应用**不能只做在这里** —— 见下方 startRunning() 之后的说明。
        // 这里先把请求值记下来，启动后再真正落地。
        self.pendingCaptureFrameDuration = frameDuration
        self.pendingCaptureFPS = fps > 0 ? fps : 60.0
        self.captureFPS = fps > 0 ? fps : 60.0

        let vOutput = AVCaptureVideoDataOutput()
        vOutput.alwaysDiscardsLateVideoFrames = true

        // 请求的像素格式 = 所选规格的**原生子类型**，不额外要求驱动做转换。
        //
        // 两个理由：
        //   1. 范围：若设备原生是 420f（全范围）却请求 420v，驱动会把 0–255 压进
        //      16–235，8 位精度白丢约 14%，我们再在着色器里用 255/219 展开，
        //      把量化误差放大成色带。跟随原生格式即可让这条转换链消失。
        //   2. 色度采样率：采集卡的 4:2:2（yuvs）色度不纵向减半，而 420v 是 4:2:0
        //      横竖都减半。同一路 HDMI 下 4:2:2 的彩色细节明显更实 ——
        //      强行把 4:2:2 转成 4:2:0 是纯粹的信息损失（OBS 也是直接用原生格式）。
        let nativeSubType: OSType = format.map {
            CMFormatDescriptionGetMediaSubType($0.formatDescription)
        } ?? CMFormatDescriptionGetMediaSubType(videoDevice.activeFormat.formatDescription)
        let requestedPixelFormat: OSType
        switch nativeSubType {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8_yuvs:
            requestedPixelFormat = nativeSubType
        default:
            requestedPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        vOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(requestedPixelFormat)
        ]
        let captureQueue = DispatchQueue(label: "com.macrife.capture.video", qos: .userInteractive)
        let outputDelegate = CaptureOutputDelegate(engine: self, generation: currentGeneration())
        self.captureOutputDelegate = outputDelegate
        vOutput.setSampleBufferDelegate(outputDelegate, queue: captureQueue)
        if session.canAddOutput(vOutput) {
            session.addOutput(vOutput)
        }

        if let aDev = audioDevice {
            if let aInput = try? AVCaptureDeviceInput(device: aDev), session.canAddInput(aInput) {
                session.addInput(aInput)
                let previewOutput = AVCaptureAudioPreviewOutput()
                previewOutput.volume = storedVolume
                if session.canAddOutput(previewOutput) {
                    session.addOutput(previewOutput)
                    self.captureAudioPreviewOutput = previewOutput
                }
            }
        }

        session.commitConfiguration()
        rifeEngine.reset()
        captureProcessingGroup.enter()
        captureProcessingQueue.async { [weak self] in
            guard let self else { return }
            defer { self.captureProcessingGroup.leave() }
            self.captureProcessingLoop()
        }
        session.startRunning()
        self.captureSession = session

        // ── 帧率必须在 startRunning() **之后**落地 ──────────────────────────
        //
        // 实测（本机 USB3 Video / UltraSemi UVC 卡）：
        //   设备默认帧率 = 1000000/20000000 = 20 fps
        //   启动前写 activeVideoMin/MaxFrameDuration → 读回 60（看着成功）
        //   session.startRunning() → 静默重置回 20 fps
        //   启动后再写（设备 + 输出连接）→ 稳定保持 60
        //
        // 这就是「面板写 60、实际只有 20」的根因：驱动在启动时会用自身默认值
        // 覆盖设备属性，只有启动后重新写入才生效。原版 MetalPlayer 同样在
        // start 之后靠 repairFrameRateAfterStartIfNeeded 兜这一下。
        self.applyCaptureFrameRate(reason: "启动后修复", device: videoDevice,
                                   connection: vOutput.connection(with: .video))

        let dim = CMVideoFormatDescriptionGetDimensions(videoDevice.activeFormat.formatDescription)
        Self.log("采集启动后格式: \(dim.width)×\(dim.height) · 设备 \(Self.fourCC(CMFormatDescriptionGetMediaSubType(videoDevice.activeFormat.formatDescription))) · 输出 \(Self.fourCC(requestedPixelFormat))")
        let w = CGFloat(dim.width > 0 ? dim.width : 1920)
        let h = CGFloat(dim.height > 0 ? dim.height : 1080)
        self.videoSize = CGSize(width: w, height: h)
        self.duration = 0
        self.url = nil

        var vTrack = VideoStreamDetail()
        vTrack.width = Int(w)
        vTrack.height = Int(h)
        vTrack.frameRate = captureFPS
        vTrack.codec = "HDMI 采集"
        vTrack.pixelFormat = Self.fourCC(requestedPixelFormat)

        var container = ContainerDetail()
        container.formatName = "采集卡直通"
        container.fileName = videoDevice.localizedName
        container.videoCount = 1

        var detail = MediaDetail()
        if let audioDevice, captureAudioPreviewOutput?.connection(with: .audio) != nil {
            var audio = AudioStreamDetail()
            audio.codec = audioDevice.localizedName
            if let format = CMAudioFormatDescriptionGetStreamBasicDescription(audioDevice.activeFormat.formatDescription) {
                audio.sampleRate = Int(format.pointee.mSampleRate)
                audio.channels = Int(format.pointee.mChannelsPerFrame)
            }
            detail.audio = audio
            container.audioCount = 1
        }
        container.streamCount = container.videoCount + container.audioCount
        Self.log("采集音频预览: " + (detail.audio?.codec ?? "未连接"))
        detail.container = container
        detail.video = vTrack
        stateLock.lock()
        self._detail = detail
        stateLock.unlock()

        self.sourceInfo = "采集卡: \(videoDevice.localizedName) · \(Int(w))x\(Int(h)) @ \(Int(captureFPS)) FPS"

        DispatchQueue.main.async { [weak self] in
            self?.startTicker()
        }
    }

    private func captureProcessingLoop() {
        while let input = captureFrameQueue.pop() {
            if isStopping { return }
            autoreleasepool {
                let frame = input.frame
                let waitMS = max(0, CACurrentMediaTime() - input.receivedHostTime) * 1000
                frameLock.lock()
                captureInputWaitSamples.append(waitMS)
                if captureInputWaitSamples.count > 120 { captureInputWaitSamples.removeFirst(captureInputWaitSamples.count - 120) }
                frameLock.unlock()
                let cadenceChanged = abs(input.contentFPS - captureContentFPS) > 0.5
                stateLock.lock()
                captureContentFrameRate = input.contentFPS
                stateLock.unlock()
                if cadenceChanged {
                    // Do not interpolate across a 30/60 transition using a stale
                    // previous frame. Keep the warmed native model and counters.
                    captureInterpolation.discardNativeHistory()
                    rifeEngine.reset()
                    Self.log(String(format: "采集内容节奏切换：%.2f fps（采集仍为 %.2f fps）", input.contentFPS, captureFPS))
                }
                if captureLatencyPolicy != nil, let previous = lastCaptureProcessedPTS,
                   frame.pts - previous > 3.0 / max(1, captureContentFPS) {
                    rifeEngine.reset()
                    captureInterpolation.discardNativeHistory()
                }
                lastCaptureProcessedPTS = frame.pts
                enqueueCaptureFrame(frame, contentFPS: input.contentFPS)
            }
        }
    }

    func handleCaptureSampleBuffer(_ sampleBuffer: CMSampleBuffer, generation gen: Int) {
        guard gen == currentGeneration(), isCaptureMode, !isStopping, let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let receivedHostTime = CACurrentMediaTime()
        let cmPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let now = clock.currentTime()

        measureActualCaptureRate(at: receivedHostTime)

        guard let pts = captureTimestampMapper.time(sourceTime: cmPTS, fallbackTime: now) else { return }
        if !captureClockStarted {
            captureClockStarted = true
            clock.reset(to: 0)
            clock.start()
        }
        // 色彩**实测**，不再写死。原版对应 VideoColorInfo.resolvedSDR(for:fullRange:is10Bit:)。
        let color = Self.resolveCaptureColor(sampleBuffer: sampleBuffer, buffer: imageBuffer)
        frameLock.lock()
        let colorChanged = (color.description != captureColorDescription)
        if colorChanged { captureColorDescription = color.description }
        let samplePixelFormat = CVPixelBufferGetPixelFormatType(imageBuffer)
        let sampleSize = CGSize(width: CVPixelBufferGetWidth(imageBuffer), height: CVPixelBufferGetHeight(imageBuffer))
        let formatChanged = capturePixelFormat != samplePixelFormat || captureBufferSize != sampleSize
        capturePixelFormat = samplePixelFormat
        captureBufferSize = sampleSize
        latestCapturePTS = pts
        latestCaptureHostTime = receivedHostTime
        captureDisplay.receive(at: receivedHostTime)
        captureLatencyTracker.receive(pts: pts, hostTime: receivedHostTime)
        frameLock.unlock()
        if colorChanged { Self.log("采集色彩: \(color.description)") }
        if formatChanged {
            stateLock.lock()
            _detail.video?.pixelFormat = Self.fourCC(samplePixelFormat)
            _detail.video?.width = Int(sampleSize.width)
            _detail.video?.height = Int(sampleSize.height)
            stateLock.unlock()
            Self.log("采集实际样本: \(Int(sampleSize.width))×\(Int(sampleSize.height)) · \(Self.fourCC(samplePixelFormat)) · Metal GPU 显示（未压缩，无需视频解码）")
        }
        let frame = DecodedVideoFrame(
            pixelBuffer: imageBuffer,
            pts: pts,
            isBT709: color.code != 0,
            colorSpaceCode: color.code,
            isFullRange: color.isFullRange,
            isInterpolated: false
        )
        noteDecodedFrames(1)
        let settings = pipelineSettings
        let selection = console30Selector.select(pts: pts, captureFPS: captureFPS,
            enabled: settings.fake60FPSOptimization == .on)
        if !selection.keep {
            frameLock.lock()
            captureRepeatedFramesSkipped += 1
            frameLock.unlock()
            return
        }
        frameLock.lock()
        if waitingForFirstCapturePair, !frame.isHDR, settings.interpolationBackend != .rifeCoreML,
           settings.rifeRateMode != .off, settings.interpolationTargetFrameRate(source: selection.contentFPS) > selection.contentFPS + 0.5 {
            captureWarmupPreview = frame
        }
        frameLock.unlock()
        FrameDumper.sampleCaptureIfRequested(frame)
        let input = CaptureInput(frame: frame, contentFPS: selection.contentFPS, receivedHostTime: receivedHostTime)
        if let policy = captureLatencyPolicy {
            let dropped = captureFrameQueue.pushKeepingNewest([input], limit: policy.inputCapacity)
            noteDroppedFrame(count: dropped)
        } else {
            // 标准档也交给同一条处理线程，切换延迟档位时不会并发访问插帧状态。
            while !isStopping, gen == currentGeneration() {
                if captureFrameQueue.push(input, timeout: 0.05) { break }
            }
        }
    }

    /// 按回调的主机时间测实际投递，设备协商值只用于比较。
    private func measureActualCaptureRate(at host: Double) {
        frameLock.lock()
        captureDeliveryRate.record(host)
        let measured = captureDeliveryRate.fps
        let shouldWarn = !captureRateWarned && measured > 0
            && pendingCaptureFPS > 0 && measured < pendingCaptureFPS * 0.85
        if shouldWarn { captureRateWarned = true }
        frameLock.unlock()

        if shouldWarn {
            Self.log(String(format: "⚠️ 采集帧率不符：请求 %.0f fps，实测仅 %.1f fps（可能受 USB 带宽、HDMI 输入节奏或驱动影响）",
                            pendingCaptureFPS, measured))
        }
    }

    /// 面板只读：采集卡**实测**投递帧率（0 = 尚未测出）。
    var captureDeliveredFPS: Double {
        frameLock.lock(); defer { frameLock.unlock() }
        return captureDeliveryRate.fps
    }

    var captureContentDescription: String {
        frameLock.lock()
        let skipped = captureRepeatedFramesSkipped
        frameLock.unlock()
        return String(format: "主机30模式 %@ · 内容 %.2f fps · 固定隔帧跳过 %d 帧",
                      pipelineSettings.fake60FPSOptimization == .on ? "开启" : "关闭",
                      captureContentFPS, skipped)
    }

    /// 面板只读：本次采集解析出的色彩信息（矩阵 / 范围 / 来源）。
    var captureColorInfo: String {
        frameLock.lock(); defer { frameLock.unlock() }
        return captureColorDescription
    }

    /// 打包 4:2:2 + 补帧的组合只提示一次。
    /// 每帧都打会淹掉日志（60 次/秒），而这件事只需被告知一次。
    private var packed422SkipWarned = false
    private var didLogHDRToneMap = false
    private func notePacked422InterpolationSkipOnce() {
        frameLock.lock()
        let first = !packed422SkipWarned
        packed422SkipWarned = true
        frameLock.unlock()
        guard first else { return }
        Self.log("YUVS/YUY2 的 Metal 转换失败，本次保留原始 4:2:2 帧直通显示，暂不补帧。")
    }

    /// 从样本缓冲**实测**解析色彩信息，而不是沿用写死的 BT.709 / 限制范围。
    ///
    /// 读取顺序（先具体后笼统）：
    ///   1. 像素缓冲的附件（kCVImageBufferYCbCrMatrixKey 等）—— 最可靠
    ///   2. 格式描述扩展（YCbCrMatrix / ColorPrimaries / FullRangeVideo）
    ///   3. 像素格式类型本身：420f = 全范围，420v = 限制范围
    /// 最后套用面板上的「自动 / 手动」覆盖档。
    private static func resolveCaptureColor(sampleBuffer: CMSampleBuffer, buffer: CVBuffer)
        -> (code: Int32, isFullRange: Bool, description: String) {

        var matrixCode: Int32?
        var range: Bool?
        var source = "默认"

        // 3) 像素格式类型是最硬的证据：420f/420f10 必为全范围，420v/420v10 必为限制范围
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            range = true; source = "像素格式 \(Self.fourCC(fmt))"
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            range = false; source = "像素格式 \(Self.fourCC(fmt))"
        default:
            break
        }

        // 1) 像素缓冲附件
        if let v = CVBufferGetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil)?.takeUnretainedValue() {
            matrixCode = Self.matrixCode(from: v as? String)
            source = "缓冲附件"
        }
        if let v = CVBufferGetAttachment(buffer, kCVImageBufferColorPrimariesKey, nil)?.takeUnretainedValue() {
            _ = v
        }

        // 2) 格式描述扩展
        if let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let ext = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
            if matrixCode == nil, let m = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String {
                matrixCode = Self.matrixCode(from: m)
                source = "格式扩展"
            }
            if let full = ext[kCMFormatDescriptionExtension_FullRangeVideo as String] as? Bool, range == nil {
                range = full
                source = "格式扩展"
            }
        }

        // 面板覆盖档优先
        let settings = PlaybackSettings.forInput(.captureCard)
        var overridden: [String] = []
        if let forced = settings.captureColorRange.forcedFullRange {
            if range != forced { overridden.append("范围") }
            range = forced
        }
        if let forced = settings.captureColorMatrix.shaderCode {
            if matrixCode != forced { overridden.append("矩阵") }
            matrixCode = forced
        }

        let code = matrixCode ?? 1
        let isFull = range ?? false
        let matrixName = code == 2 ? "BT.2020" : (code == 1 ? "BT.709" : "BT.601")
        let rangeName = isFull ? "全范围 0–255" : "限制 16–235"
        var text = "\(matrixName) · \(rangeName) · 来源=\(source)"
        if !overridden.isEmpty { text += " · 已被面板覆盖(\(overridden.joined(separator: "/")))" }
        return (code, isFull, text)
    }

    /// Adobe/AVFoundation 的 YCbCr 矩阵常量字符串 → 着色器代号（0/1/2）。
    private static func matrixCode(from name: String?) -> Int32? {
        guard let name else { return nil }
        if name == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String { return 1 }
        if name == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String { return 2 }
        if name == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String { return 0 }
        if name == kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String { return 0 }
        return nil
    }

    private static func fourCC(_ v: OSType) -> String {
        let bytes: [UInt8] = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xff) }
        return String(bytes: bytes, encoding: .ascii) ?? "?"
    }
}

private final class CaptureOutputDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    weak var engine: PlaybackEngine?
    private let generation: Int
    init(engine: PlaybackEngine, generation: Int) {
        self.engine = engine
        self.generation = generation
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        engine?.handleCaptureSampleBuffer(sampleBuffer, generation: generation)
    }
}

#else

// MARK: - 关闭 USE_FFMPEG 时的占位实现
//
// 保持与外层完全相同的 API 表面，让 UI 层不必写条件编译就能编译通过。

import Foundation
import CoreGraphics

enum PlaybackState: Equatable {
    case idle, opening, playing, paused, ended
    case failed(String)
    var isActive: Bool { self == .playing }
}

protocol PlaybackEngineDelegate: AnyObject {
    func playbackEngine(_ engine: PlaybackEngine, didChange state: PlaybackState)
    func playbackEngine(_ engine: PlaybackEngine, didUpdateTime time: Double, duration: Double)
}

final class PlaybackEngine {
    weak var delegate: PlaybackEngineDelegate?
    private(set) var url: URL?
    private(set) var duration: Double = 0
    private(set) var videoSize: CGSize = .zero
    private(set) var sourceInfo: String = "FFmpeg 未启用"
    var hasVideo: Bool { false }
    var hasAudio: Bool { false }
    var currentTime: Double { 0 }
    var state: PlaybackState = .idle
    var isPlaying: Bool { false }
    var volume: Float = 1

    /// 与真实实现逐条对应（Tab 监看面板用）。
    private(set) var tracks: [TrackInfo] = []
    private(set) var detail = MediaDetail()
    var audioTracks: [TrackInfo] { [] }
    var subtitleTracks: [TrackInfo] { [] }
    var currentAudioStreamIndex: Int? { nil }
    var selectedAudioStreamIndex: Int { -1 }
    var currentSubtitleStreamIndex: Int? { nil }
    var selectedSubtitleStreamIndex: Int { -1 }

    func selectAudioTrack(_ index: Int) {}
    func selectSubtitleTrack(_ index: Int) {}
    func disableSubtitles() {}

    func snapshotCounters() -> PlaybackCounters {
        var c = PlaybackCounters()
        c.stateText = "FFmpeg 未启用"
        return c
    }

    /// 与真实实现同名同义：就地重建管线。占位实现没有管线，如实空转。
    func reloadInPlace() {}

    func open(url: URL) throws {
        throw PlaybackUnavailableError()
    }
    func play() {}
    func pause() {}
    func togglePlayPause() {}
    func seek(to seconds: Double) {}
    func shutdown() {}
    func nextFrameForDisplay() -> DecodedVideoFrame? { nil }
}

struct PlaybackUnavailableError: LocalizedError {
    var errorDescription: String? { "FFmpeg 未启用（缺少 USE_FFMPEG 编译条件）" }
}

#endif
