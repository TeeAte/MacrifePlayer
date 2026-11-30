import AppKit
import SwiftUI

enum AppSettingsCategory: CaseIterable, Hashable, Identifiable {
    case subtitles, danmaku, video, captureCard

    var id: Self { self }

    var title: String {
        switch self {
        case .subtitles: return L10n.t("subtitles")
        case .danmaku: return MPText.t("弹幕", "Danmaku")
        case .video: return MPText.t("视频", "Video")
        case .captureCard: return MPText.t("采集卡", "Capture Card")
        }
    }

    var icon: String {
        switch self {
        case .subtitles: return "captions.bubble"
        case .danmaku: return "text.bubble"
        case .video: return "film"
        case .captureCard: return "video"
        }
    }
}

private final class AppSettingsNavigation: ObservableObject {
    @Published var selection: AppSettingsCategory = .subtitles
}

final class AppSettingsWindowController: NSWindowController {
    private let navigation = AppSettingsNavigation()

    init(onSubtitleSettingsChange: @escaping (SubtitleSettings) -> Void,
         onDanmakuAppearanceChange: @escaping (DanmakuAppearance) -> Void,
         onOpenCaptureDevice: @escaping () -> Void) {
        let view = AppSettingsView(navigation: navigation, onSubtitleSettingsChange: onSubtitleSettingsChange,
                                   onDanmakuAppearanceChange: onDanmakuAppearanceChange,
                                   onOpenCaptureDevice: onOpenCaptureDevice)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 610),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = MPText.t("设置", "Settings")
        window.contentMinSize = NSSize(width: 540, height: 420)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentView = NSHostingView(rootView: view)
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { nil }

    func show(category: AppSettingsCategory) {
        navigation.selection = category
        showWindow(nil)
    }
}

private struct AppSettingsView: View {
    @ObservedObject var navigation: AppSettingsNavigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedCategory: AppSettingsCategory?
    @State private var subtitles = SubtitleSettings.load()
    @State private var danmaku = DanmakuAppearance.load()
    let onSubtitleSettingsChange: (SubtitleSettings) -> Void
    let onDanmakuAppearanceChange: (DanmakuAppearance) -> Void
    let onOpenCaptureDevice: () -> Void

    private var categorySwitchAnimation: Animation? {
        reduceMotion ? nil : .easeIn(duration: 0.10)
    }

    var body: some View {
        let category = navigation.selection
        HStack(spacing: 0) {
            sidebar

            ZStack {
                detail(for: category)
                    .id(category)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .offset(x: 12, y: 0).combined(with: .opacity),
                        removal: .opacity
                    ))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(categorySwitchAnimation, value: category)
        }
        .onChange(of: subtitles) { _, settings in
            settings.save()
            onSubtitleSettingsChange(settings)
        }
        .onChange(of: danmaku) { _, appearance in
            appearance.save()
            onDanmakuAppearanceChange(appearance)
        }
    }

    private var sidebar: some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        let rowHeight: CGFloat = 36
        let rowSpacing: CGFloat = 4
        let selection = navigation.selection
        let selectedIndex = AppSettingsCategory.allCases.firstIndex(of: selection) ?? 0
        let selectionFill = colorScheme == .dark
            ? Color(red: 0.09, green: 0.24, blue: 0.56)
            : Color(red: 0.09, green: 0.30, blue: 0.74)

        return VStack(spacing: rowSpacing) {
            ForEach(AppSettingsCategory.allCases) { category in
                let selected = category == selection
                Button {
                    navigation.selection = category
                    focusedCategory = category
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: category.icon)
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 20)
                            .accessibilityHidden(true)
                        Text(category.title)
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(selected ? Color.white : .primary)
                    .animation(categorySwitchAnimation, value: selected)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .focusable()
                .focused($focusedCategory, equals: category)
                .focusEffectDisabled()
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .background(alignment: .top) {
            SidebarSelectionHighlight(rowPosition: CGFloat(selectedIndex), rowHeight: rowHeight, rowSpacing: rowSpacing)
                .fill(selectionFill)
                .animation(categorySwitchAnimation, value: selection)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onMoveCommand(perform: moveSidebarFocus)
        .padding(8)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.primary.opacity(0.045), in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .frame(width: 152)
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 12)
    }

    private func moveSidebarFocus(_ direction: MoveCommandDirection) {
        let categories = AppSettingsCategory.allCases
        guard let focusedCategory, let index = categories.firstIndex(of: focusedCategory) else { return }
        let next: Int
        switch direction {
        case .up: next = index - 1
        case .down: next = index + 1
        default: return
        }
        guard categories.indices.contains(next) else { return }
        navigation.selection = categories[next]
        self.focusedCategory = categories[next]
    }

    @ViewBuilder
    private func detail(for category: AppSettingsCategory) -> some View {
        switch category {
        case .subtitles:
            SubtitleSettingsView(settings: $subtitles)
        case .danmaku:
            DanmakuSettingsView(appearance: $danmaku)
        case .video, .captureCard:
            PlaybackProfileSettingsView(input: category == .video ? .videoFile : .captureCard,
                                        onOpenCaptureDevice: onOpenCaptureDevice)
        }
    }
}

private struct SidebarSelectionHighlight: Shape {
    var rowPosition: CGFloat
    let rowHeight: CGFloat
    let rowSpacing: CGFloat

    var animatableData: CGFloat {
        get { rowPosition }
        set { rowPosition = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let stretch = abs(sin(.pi * rowPosition))
        let height = rowHeight + 7 * stretch
        let inset = 2 * stretch
        let centerY = rect.minY + rowHeight / 2 + rowPosition * (rowHeight + rowSpacing)
        return Path(roundedRect: CGRect(x: rect.minX + inset, y: centerY - height / 2,
                                        width: rect.width - 2 * inset, height: height),
                    cornerRadius: 10 + 2 * stretch)
    }
}

private struct PlaybackProfileSettingsView: View {
    let input: PlaybackInputKind
    let onOpenCaptureDevice: () -> Void

    @State private var decoder = DecodeMode.hardware
    @State private var deinterlace = DeinterlaceMode.auto
    @State private var toneMapping = HDRToneMappingMode.auto
    @State private var colorRange = CaptureColorRange.auto
    @State private var colorMatrix = CaptureColorMatrix.auto

    private var settings: PlaybackSettings { PlaybackSettings.forInput(input) }

    var body: some View {
        Form {
            if input == .videoFile {
                Section {
                    Picker(MPText.t("解码方式", "Decoder"), selection: binding(\.decodeMode, $decoder)) {
                        Text(MPText.t("硬件解码", "Hardware")).tag(DecodeMode.hardware)
                        Text(MPText.t("软件解码", "Software")).tag(DecodeMode.software)
                    }
                    Picker(MPText.t("反交错", "Deinterlacing"), selection: binding(\.deinterlaceMode, $deinterlace)) {
                        Text(MPText.t("自动", "Automatic")).tag(DeinterlaceMode.auto)
                        Text(MPText.t("强制开启", "Always On")).tag(DeinterlaceMode.on)
                        Text(MPText.t("关闭", "Off")).tag(DeinterlaceMode.off)
                    }
                } header: {
                    Text(MPText.t("视频播放", "Video Playback"))
                } footer: {
                    Text(MPText.t("自动反交错会识别隔行视频，减轻运动画面的梳齿。",
                                  "Automatic deinterlacing detects interlaced video and reduces combing in motion."))
                }
            } else {
                Section {
                    Button(MPText.t("采集设备与输入格式…", "Capture Device and Input Format…"),
                           action: onOpenCaptureDevice)
                } header: {
                    Text(MPText.t("输入设备", "Input Device"))
                }
            }

            Section {
                if input == .captureCard {
                    Picker(MPText.t("色彩范围", "Color Range"), selection: binding(\.captureColorRange, $colorRange)) {
                        Text(MPText.t("自动", "Automatic")).tag(CaptureColorRange.auto)
                        Text(MPText.t("限制范围（16–235）", "Limited Range (16–235)")).tag(CaptureColorRange.limited)
                        Text(MPText.t("全范围（0–255）", "Full Range (0–255)")).tag(CaptureColorRange.full)
                    }
                    Picker(MPText.t("色度矩阵", "Color Matrix"), selection: binding(\.captureColorMatrix, $colorMatrix)) {
                        Text(MPText.t("自动", "Automatic")).tag(CaptureColorMatrix.auto)
                        Text("BT.709").tag(CaptureColorMatrix.bt709)
                        Text("BT.601").tag(CaptureColorMatrix.bt601)
                        Text("BT.2020").tag(CaptureColorMatrix.bt2020)
                    }
                }
                Picker(MPText.t("HDR 转 SDR", "HDR to SDR"), selection: binding(\.hdrToneMapping, $toneMapping)) {
                    Text(MPText.t("自动", "Automatic")).tag(HDRToneMappingMode.auto)
                    Text("ACES Filmic").tag(HDRToneMappingMode.aces)
                    Text("Hable").tag(HDRToneMappingMode.hable)
                    Text("ITU-R BT.2446a").tag(HDRToneMappingMode.bt2446a)
                    Text("Reinhard").tag(HDRToneMappingMode.reinhard)
                    Text(MPText.t("关闭", "Off")).tag(HDRToneMappingMode.off)
                }
            } header: {
                Text(MPText.t("画面", "Picture"))
            }

            InterpolationSettingsSections(settings: settings)
        }
        .formStyle(.grouped)
        .pickerStyle(.menu)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: .playbackSettingsDidChange).receive(on: RunLoop.main)) { _ in
            refresh()
        }
    }

    private func binding<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<PlaybackSettings, Value>,
                                           _ value: Binding<Value>) -> Binding<Value> {
        Binding(get: { value.wrappedValue }, set: { newValue in
            if settings[keyPath: keyPath] != newValue {
                settings[keyPath: keyPath] = newValue
            }
            value.wrappedValue = newValue
        })
    }

    private func refresh() {
        let settings = settings
        decoder = settings.decodeMode
        deinterlace = settings.deinterlaceMode
        toneMapping = settings.hdrToneMapping
        colorRange = settings.captureColorRange
        colorMatrix = settings.captureColorMatrix
    }
}

private struct SubtitleSettingsView: View {
    @Binding var settings: SubtitleSettings
    private let delayStep = 50
    private static let fontChoices: [(family: String, name: String)] = [
        ("PingFang SC", MPText.t("苹方", "PingFang SC")),
        ("Songti SC", MPText.t("宋体", "Songti SC")),
        ("Kaiti SC", MPText.t("楷体", "Kaiti SC")),
        ("Arial", "Arial"),
        ("Avenir Next", "Avenir Next"),
        ("Georgia", "Georgia"),
        ("Menlo", "Menlo"),
    ]

    var body: some View {
        Form {
            Section {
                SubtitleStylePreview(settings: settings)
                    .frame(maxWidth: 352)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(MPText.t("字幕样式预览", "Subtitle style preview"))
            } header: {
                Text(MPText.t("样式预览", "Style Preview"))
            }

            Section {
                Picker(MPText.t("字体", "Font"), selection: $settings.style.fontFamily) {
                    Text(MPText.t("跟随字幕", "From Subtitle")).tag(nil as String?)
                    ForEach(Self.fontChoices, id: \.family) { font in
                        Text(font.name).tag(Optional(font.family))
                    }
                    if let family = settings.style.fontFamily, !Self.fontChoices.contains(where: { $0.family == family }) {
                        Text(family).tag(Optional(family))
                    }
                }
                .pickerStyle(.menu)
                slider(MPText.t("文字大小", "Text Size"), value: $settings.scale,
                       range: SubtitleSettings.scaleRange, step: 5, readout: "\(settings.scale)%")
                slider(MPText.t("垂直上移", "Raise From Bottom"), value: $settings.verticalPosition,
                       range: SubtitleSettings.positionRange, readout: "\(settings.verticalPosition)%")
            } header: {
                Text(MPText.t("文字样式", "Text Appearance"))
            } footer: {
                Text(MPText.t("适用于文本字幕。ASS 字幕中的固定位置由字幕文件决定。",
                              "Applies to text subtitles. Fixed positions in ASS subtitles follow the file."))
            }

            Section {
                Toggle(MPText.t("自定义描边与阴影", "Customize Outline and Shadow"),
                       isOn: $settings.style.overridesOutlineAndShadow)
                slider(MPText.t("描边宽度", "Outline Width"), value: $settings.style.outlineWidth,
                       range: SubtitleSettings.Style.effectRange, readout: effectText(settings.style.outlineWidth))
                    .disabled(!settings.style.overridesOutlineAndShadow)
                slider(MPText.t("阴影距离", "Shadow Distance"), value: $settings.style.shadowDistance,
                       range: SubtitleSettings.Style.effectRange, readout: effectText(settings.style.shadowDistance))
                    .disabled(!settings.style.overridesOutlineAndShadow)
            } header: {
                Text(MPText.t("描边与阴影", "Outline and Shadow"))
            } footer: {
                Text(MPText.t("数值设为 0 可单独关闭效果。部分 ASS 动画、定位和特效字幕会保留原样。",
                              "Set either value to 0 to turn off that effect. Some positioned or animated ASS events keep their original styling."))
            }

            Section {
                delayControls
                Button(MPText.t("偏移归零", "Reset Offset")) {
                    settings.delayMilliseconds = 0
                }
                .disabled(settings.delayMilliseconds == 0)
            } header: {
                Text(MPText.t("同步", "Timing"))
            } footer: {
                Text(MPText.t("负值提前显示，正值延后显示。", "Negative values show subtitles earlier. Positive values show them later."))
            }

            Section {
                Button(MPText.t("恢复字幕默认设置", "Restore Subtitle Defaults")) {
                    settings = SubtitleSettings()
                }
                .disabled(settings == SubtitleSettings())
            }
        }
        .formStyle(.grouped)
    }

    private func effectText(_ value: Int) -> String {
        value == 0 ? MPText.t("关闭", "Off") : value.formatted()
    }

    private var delayControls: some View {
        let title = MPText.t("字幕偏移", "Subtitle Offset")
        let range = SubtitleSettings.delayRange
        let selection = steppedSliderValue($settings.delayMilliseconds, step: Double(delayStep))
        return LabeledContent(title) {
            HStack(spacing: 12) {
                Slider(value: selection, in: Double(range.lowerBound)...Double(range.upperBound))
                    .accessibilityLabel(title)
                    .accessibilityValue(delayText)
                Stepper(value: $settings.delayMilliseconds, in: range, step: delayStep) {
                    Text(delayText)
                        .monospacedDigit()
                        .frame(width: 67, alignment: .trailing)
                }
                .fixedSize()
                .accessibilityLabel(MPText.t("以 50 毫秒微调字幕偏移", "Fine-tune offset in 50 ms steps"))
                .accessibilityValue(delayText)
            }
            .frame(maxWidth: 260)
        }
    }

    private var delayText: String {
        let offset = settings.delayMilliseconds
        let sign = offset > 0 ? "+" : offset < 0 ? "−" : ""
        return "\(sign)\(abs(offset)) ms"
    }

}

private func slider(_ title: String, value: Binding<Int>, range: ClosedRange<Int>,
                    step: Double = 1, readout: String) -> some View {
    let selection = steppedSliderValue(value, step: step)
    let bounds = Double(range.lowerBound)...Double(range.upperBound)
    return LabeledContent(title) {
        HStack(spacing: 12) {
            Slider(value: selection, in: bounds, step: step)
                .accessibilityLabel(title)
                .accessibilityValue(readout)
            Text(readout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 73, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: 260)
    }
}

private func steppedSliderValue(_ value: Binding<Int>, step: Double) -> Binding<Double> {
    Binding(get: { Double(value.wrappedValue) }, set: {
        value.wrappedValue = Int(($0 / step).rounded() * step)
    })
}

private struct DanmakuSettingsView: View {
    @Binding var appearance: DanmakuAppearance

    var body: some View {
        Form {
            Section {
                preview
                Picker(MPText.t("字体", "Font"), selection: $appearance.typeface) {
                    ForEach(DanmakuAppearance.Typeface.allCases, id: \.self) { font in
                        Text(font.title).tag(font)
                    }
                }
                slider(MPText.t("字号", "Text Size"), value: $appearance.sizePercent,
                       range: DanmakuAppearance.sizeRange, step: 5, readout: "\(appearance.sizePercent)%")
                slider(MPText.t("不透明度", "Opacity"), value: $appearance.opacityPercent,
                       range: DanmakuAppearance.opacityRange, step: 5, readout: "\(appearance.opacityPercent)%")
            } header: {
                Text(MPText.t("文字样式", "Text Appearance"))
            }

            Section {
                slider(MPText.t("滚动速度", "Scroll Speed"), value: $appearance.speedPercent,
                       range: DanmakuAppearance.speedRange, step: 5, readout: "\(appearance.speedPercent)%")
                Picker(MPText.t("滚动和顶部弹幕区域", "Scrolling and Top Area"), selection: $appearance.area) {
                    ForEach(DanmakuAppearance.Area.allCases, id: \.self) { area in
                        Text(area.title).tag(area)
                    }
                }
                Button(MPText.t("恢复默认", "Restore Defaults")) { appearance = DanmakuAppearance() }
                    .disabled(appearance == DanmakuAppearance())
            } header: {
                Text(MPText.t("播放", "Playback"))
            }
        }
        .formStyle(.grouped)
    }

    private var preview: some View {
        let size = CGFloat(22 * appearance.sizePercent) / 100
        let font = appearance.typeface.font(size: size)
        return Text(MPText.t("这是一条弹幕", "A danmaku comment"))
            .font(.custom(font.fontName, size: size))
            .foregroundStyle(.white)
            .shadow(color: .black, radius: 1.5)
            .opacity(Double(appearance.opacityPercent) / 100)
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel(MPText.t("弹幕样式预览", "Danmaku appearance preview"))
    }
}

private struct SubtitleStylePreview: View {
    let settings: SubtitleSettings
    private static let sample = MPText.t("这是一行字幕示例。", "This is a sample subtitle.")
    #if USE_FFMPEG
    @State private var renderer: AssSubtitleRenderer?
    @State private var image: CGImage?
    #endif

    var body: some View {
        LinearGradient(colors: [Color(red: 0.24, green: 0.33, blue: 0.45),
                                Color(red: 0.09, green: 0.12, blue: 0.18)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                #if USE_FFMPEG
                if let image {
                    Image(decorative: image, scale: 1).resizable()
                }
                #else
                GeometryReader { geometry in
                    let size = 14 * Double(settings.scale) / 100
                    let shadow = settings.style.overridesOutlineAndShadow ? Double(settings.style.shadowDistance) : 0
                    Text(Self.sample)
                        .font(settings.style.fontFamily.map { .custom($0, size: size) } ?? .system(size: size))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(shadow > 0 ? 0.7 : 0), radius: 0, x: shadow, y: shadow)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 8 + geometry.size.height * Double(settings.verticalPosition) / 100)
                }
                #endif
            }
            .clipShape(.rect(cornerRadius: 8))
            #if USE_FFMPEG
            .onAppear(perform: refreshPreview)
            .onChange(of: settings) { old, new in
                if !old.hasSameAppearance(as: new) {
                    refreshPreview()
                }
            }
            #endif
    }

    #if USE_FFMPEG
    private func refreshPreview() {
        if renderer == nil {
            let srt = "1\n00:00:00,000 --> 00:00:02,000\n\(Self.sample)\n"
            guard let script = SubtitleFormat.toASS(data: Data(srt.utf8), path: "preview.srt") else { return }
            renderer = AssSubtitleRenderer(script: String(decoding: script, as: UTF8.self))
        }
        renderer?.setAppearance(settings)
        guard let bitmap = renderer?.snapshot(at: 1, width: 640, height: 360) else { return }
        image = bitmap.makeCGImage()
    }
    #endif
}
