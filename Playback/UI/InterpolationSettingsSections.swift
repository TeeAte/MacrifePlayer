import SwiftUI

/// 嵌入视频或采集卡设置页，直接读写该输入的 PlaybackSettings。
struct InterpolationSettingsSections: View {
    private struct Values {
        let rate: RIFERateMode
        let customFPS: Double
        let backend: InterpolationBackend
        let model: RIFEModelChoice
        let precision: RIFEComputePrecision
        let resolution: FlowInferenceResolution
        let latency: CaptureLowLatencyMode
        let consoleMode: Fake60OptimizationMode
        let bufferSeconds: Double
        let bufferMemory: Int
        let sceneDetection: Bool
        let sceneThreshold: Double
        let staticSkip: Bool
        let staticThreshold: Double

        init(_ settings: PlaybackSettings) {
            rate = settings.rifeRateMode
            customFPS = settings.rifeCustomTargetFps
            backend = settings.interpolationBackend
            model = settings.rifeModel
            precision = settings.rifePrecision
            resolution = settings.interpolationFlowResolution
            latency = settings.captureLowLatencyMode
            consoleMode = settings.fake60FPSOptimization
            bufferSeconds = settings.fileBufferSeconds
            bufferMemory = settings.fileBufferMemoryMB
            sceneDetection = settings.rifeTransitionDetection
            sceneThreshold = settings.rifeSceneThreshold
            staticSkip = settings.rifeStaticFrameSkip
            staticThreshold = settings.rifeStaticThreshold
        }
    }

    private let settings: PlaybackSettings
    @State private var values: Values

    init(settings: PlaybackSettings) {
        self.settings = settings
        _values = State(initialValue: Values(settings))
    }

    var body: some View {
        Group {
            Section {
                Picker(MPText.t("目标帧率", "Target Frame Rate"), selection: binding(\.rate, \.rifeRateMode)) {
                    ForEach(RIFERateMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                if values.rate == .customFps {
                    slider(MPText.t("自定义帧率", "Custom Frame Rate"),
                           value: binding(\.customFPS, \.rifeCustomTargetFps),
                           range: 24...240, step: 0.5,
                           readout: String(format: "%.1f FPS", values.customFPS))
                }
            } header: {
                Text(MPText.t("AI 补帧", "Frame Interpolation"))
            }

            modelSection

            if settings.inputKind != .captureCard || values.backend != .appleVideoToolbox {
                resolutionSection
            }
            if settings.inputKind == .captureCard {
                captureSection
            } else {
                bufferSection
            }
            if values.backend == .rifeCoreML {
                protectionSection
            }

            Section {
                Button(MPText.t("恢复补帧与相关画面默认设置", "Restore Interpolation and Picture Defaults")) {
                    settings.resetRIFEToDefaults()
                    refresh()
                }
                .help(settings.inputKind == .videoFile
                      ? MPText.t("同时重置反交错和 HDR 转 SDR。", "Also resets deinterlacing and HDR tone mapping.")
                      : MPText.t("同时重置 HDR 转 SDR。", "Also resets HDR tone mapping."))
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: .playbackSettingsDidChange).receive(on: RunLoop.main)) { _ in
            refresh()
        }
    }

    private var modelSection: some View {
        Section {
            Picker(MPText.t("补帧后端", "Interpolation Backend"), selection: binding(\.backend, \.interpolationBackend)) {
                ForEach(InterpolationBackend.allCases, id: \.self) { backend in
                    Text(backend.title).tag(backend)
                }
            }
            if values.backend == .rifeCoreML {
                Picker(MPText.t("模型权重", "Model Weights"), selection: binding(\.model, \.rifeModel)) {
                    ForEach(RIFEModelChoice.allCases, id: \.self) { model in
                        Text(model.menuTitle).tag(model)
                    }
                }
            } else {
                LabeledContent(MPText.t("模型权重", "Model Weights"), value: builtInModel)
            }
            if settings.availableComputePrecisions.count > 1 {
                Picker(MPText.t("数值精度", "Compute Precision"), selection: binding(\.precision, \.rifePrecision)) {
                    ForEach(settings.availableComputePrecisions, id: \.self) { precision in
                        Text(precision.title).tag(precision)
                    }
                }
            } else {
                LabeledContent(MPText.t("数值精度", "Compute Precision"), value: settings.computePrecisionDescription)
            }
        } header: {
            Text(MPText.t("补帧后端与模型", "Backend and Model"))
        } footer: {
            Text(backendDescription)
        }
    }

    private var resolutionSection: some View {
        let sourceSizeComposite = values.backend.usesRifeMetalRuntime || values.backend == .vtOpticalFlow
        return Section {
            Picker(MPText.t("光流分辨率", "Flow Resolution"), selection: binding(\.resolution, \.interpolationFlowResolution)) {
                ForEach(settings.availableFlowResolutions, id: \.self) { resolution in
                    Text(sourceSizeComposite
                         ? MPText.t("\(resolution.title) · 原尺寸合成", "\(resolution.title) · Source-size composite")
                         : resolution.title)
                        .tag(resolution)
                }
            }
        } header: {
            Text(MPText.t("光流推理分辨率", "Flow Inference Resolution"))
        } footer: {
            Text(values.backend == .rifeCoreML || sourceSizeComposite
                 ? MPText.t("只调整运动估计的计算量，最终仍按源尺寸合成。", "Changes the motion estimation workload while keeping the source-size composite.")
                 : MPText.t("降低推理尺寸可以节省计算，也可能让补帧画面偏软。", "Lower inference sizes reduce computation and may soften interpolated frames."))
        }
    }

    private var captureSection: some View {
        Section {
            Picker(MPText.t("采集延迟", "Capture Latency"), selection: binding(\.latency, \.captureLowLatencyMode)) {
                Text(MPText.t("极限电竞", "Lowest Latency")).tag(CaptureLowLatencyMode.extreme)
                Text(MPText.t("平衡抗抖动", "Balanced")).tag(CaptureLowLatencyMode.balanced)
            }
            Picker(MPText.t("内容模式", "Content Mode"), selection: Binding(get: { values.consoleMode }, set: { mode in
                guard settings.fake60FPSOptimization != mode else { return }
                settings.fake60FPSOptimization = mode
                if mode == .on { settings.rifeRateMode = .fps60 }
                refresh()
            })) {
                Text(MPText.t("原始输入", "Original Input")).tag(Fake60OptimizationMode.off)
                Text(MPText.t("主机 30 FPS（补到 60 FPS）", "Console 30 FPS (interpolate to 60 FPS)")).tag(Fake60OptimizationMode.on)
            }
        } header: {
            Text(MPText.t("采集延迟策略", "Capture Latency Policy"))
        } footer: {
            Text(MPText.t("主机 30 FPS 模式需要 60 FPS 采集。原生 60 FPS 游戏可选原始输入。",
                          "Console 30 FPS mode requires 60 FPS capture. Use Original Input for native 60 FPS games."))
        }
    }

    private var bufferSection: some View {
        let times = Set([0.5, 1, 2, 4, values.bufferSeconds]).sorted()
        let budgets = Set([256, 512, 1024, 2048, values.bufferMemory]).sorted()
        return Section {
            Picker(MPText.t("预缓冲时长", "Prebuffer Duration"), selection: binding(\.bufferSeconds, \.fileBufferSeconds)) {
                ForEach(times, id: \.self) { seconds in
                    Text("\(seconds.formatted()) s").tag(seconds)
                }
            }
            Picker(MPText.t("帧缓存预算", "Frame Cache Budget"), selection: binding(\.bufferMemory, \.fileBufferMemoryMB)) {
                ForEach(budgets, id: \.self) { budget in
                    Text("\(budget) MB").tag(budget)
                }
            }
        } header: {
            Text(MPText.t("视频预计算与缓冲", "Video Precomputation and Buffering"))
        } footer: {
            Text(MPText.t("缓存耗尽后按设定时长回填，实际容量受分辨率和内存预算限制。模型内存另计。",
                          "When the buffer runs out, it refills to the configured duration within the frame size and memory budget. Model memory is separate."))
        }
    }

    private var protectionSection: some View {
        Section {
            Toggle(MPText.t("镜头转场保护", "Scene Change Protection"), isOn: binding(\.sceneDetection, \.rifeTransitionDetection))
            slider(MPText.t("转场灵敏度", "Scene Threshold"),
                   value: binding(\.sceneThreshold, \.rifeSceneThreshold),
                   range: 0.05...0.80, step: 0.05,
                   readout: values.sceneThreshold.formatted(.percent.precision(.fractionLength(0))))
                .disabled(!values.sceneDetection)
            Toggle(MPText.t("跳过静止与微动画面", "Skip Static and Near-Static Frames"), isOn: binding(\.staticSkip, \.rifeStaticFrameSkip))
            slider(MPText.t("静止判定阈值", "Static Threshold"),
                   value: binding(\.staticThreshold, \.rifeStaticThreshold),
                   range: 0.005...0.10, step: 0.005,
                   readout: values.staticThreshold.formatted(.percent.precision(.fractionLength(1))))
                .disabled(!values.staticSkip)
        } header: {
            Text(MPText.t("RIFE 转场与静帧保护", "RIFE Scene and Static Frame Protection"))
        }
    }

    private var builtInModel: String {
        switch values.backend {
        case .rifeCoreML: return values.model.menuTitle
        case .appleVideoToolbox: return MPText.t("Apple 系统模型", "Apple system model")
        case .vtOpticalFlow: return "Apple Optical Flow"
        case .metalFX: return "MetalFX"
        case .rifeMetalFast: return "RIFE v4.25 · Metal"
        case .odfVFI: return MPText.t("RIFE v4.25 · 四阶段", "RIFE v4.25 · Four-stage")
        }
    }

    private var backendDescription: String {
        switch values.backend {
        case .rifeCoreML:
            return MPText.t("分辨率对应实际模型包，当前提供 FP16。较高档位需要更多算力。",
                            "Each resolution uses its compiled FP16 model. Higher resolutions require more compute.")
        case .appleVideoToolbox:
            return settings.inputKind == .captureCard
                ? MPText.t("按采集源尺寸处理整幅画面。支持 SDR 2X，失败时回退 RIFE。",
                           "Processes the entire frame at capture resolution. Supports SDR 2X and falls back to RIFE.")
                : MPText.t("按所选尺寸推理。支持 SDR 2X，失败时回退 RIFE。",
                           "Runs inference at the selected size. Supports SDR 2X and falls back to RIFE.")
        case .vtOpticalFlow:
            return MPText.t("需要 macOS 15.4。低分辨率仅用于运动估计，最终按源尺寸合成。支持 SDR 2X，失败时回退 Core ML RIFE。",
                            "Requires macOS 15.4. Motion estimation runs at a lower resolution and composites at source size. Supports SDR 2X and falls back to Core ML RIFE.")
        case .metalFX:
            return MPText.t("实验性后端。需要 macOS 26 和受支持的 GPU，支持 SDR 2X，失败时回退 RIFE。",
                            "Experimental backend. Requires macOS 26 and a supported GPU, supports SDR 2X, and falls back to RIFE.")
        case .rifeMetalFast, .odfVFI:
            return MPText.t("光流低档位优先实时，较高档位增加计算量。按源尺寸合成，支持 SDR 2X，失败时回退 Core ML RIFE。",
                            "Lower flow resolutions favor real-time playback. Higher settings require more compute. Composites at source size, supports SDR 2X, and falls back to Core ML RIFE.")
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                        step: Double, readout: String) -> some View {
        let selection = Binding(get: { value.wrappedValue }, set: { newValue in
            let offset = ((newValue - range.lowerBound) / step).rounded() * step
            value.wrappedValue = min(range.upperBound, range.lowerBound + offset)
        })
        return LabeledContent(title) {
            HStack(spacing: 12) {
                Slider(value: selection, in: range)
                    .accessibilityLabel(title)
                    .accessibilityValue(readout)
                Text(readout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: 250)
        }
    }

    private func binding<Value: Equatable>(_ value: KeyPath<Values, Value>,
                                           _ property: ReferenceWritableKeyPath<PlaybackSettings, Value>) -> Binding<Value> {
        Binding(get: { values[keyPath: value] }, set: { newValue in
            guard settings[keyPath: property] != newValue else { return }
            settings[keyPath: property] = newValue
            refresh()
        })
    }

    private func refresh() {
        values = Values(settings)
    }
}
