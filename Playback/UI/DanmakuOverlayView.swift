import AppKit
import QuartzCore

struct DanmakuAppearance: Codable, Equatable {
    enum Typeface: String, Codable, CaseIterable {
        case pingFang, system, songti

        var title: String {
            switch self {
            case .pingFang: return MPText.t("苹方", "PingFang SC")
            case .system: return MPText.t("系统字体", "System")
            case .songti: return MPText.t("宋体", "Songti SC")
            }
        }

        func font(size: CGFloat) -> NSFont {
            let name: String?
            switch self {
            case .pingFang: name = "PingFangSC-Medium"
            case .system: name = nil
            case .songti: name = "STSongti-SC-Regular"
            }
            return name.flatMap { NSFont(name: $0, size: size) }
                ?? NSFont.systemFont(ofSize: size, weight: .medium)
        }
    }

    enum Area: String, Codable, CaseIterable {
        case quarter, half, twoThirds

        var fraction: CGFloat {
            switch self {
            case .quarter: return 0.25
            case .half: return 0.5
            case .twoThirds: return 2.0 / 3.0
            }
        }

        var title: String {
            switch self {
            case .quarter: return MPText.t("上方 1/4", "Top Quarter")
            case .half: return MPText.t("上半屏", "Top Half")
            case .twoThirds: return MPText.t("上方 2/3", "Top Two Thirds")
            }
        }
    }

    static let sizeRange = 60...150
    static let opacityRange = 15...100
    static let speedRange = 50...200
    private static let defaultsKey = "macrife.bilibiliDanmakuAppearance"

    var typeface: Typeface = .pingFang
    var sizePercent = 100
    var opacityPercent = 90
    var speedPercent = 100
    var area: Area = .half

    static func load() -> Self {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              var saved = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        saved.sizePercent = min(sizeRange.upperBound, max(sizeRange.lowerBound, saved.sizePercent))
        saved.opacityPercent = min(opacityRange.upperBound, max(opacityRange.lowerBound, saved.opacityPercent))
        saved.speedPercent = min(speedRange.upperBound, max(speedRange.lowerBound, saved.speedPercent))
        return saved
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
    }
}

final class DanmakuOverlayView: NSView {
    private struct Lane {
        var mode: DanmakuComment.Mode?
        var nextStart = -Double.infinity
        var end = -Double.infinity
    }

    private struct VisibleComment {
        let comment: DanmakuComment
        let layer: CATextLayer
        let y: CGFloat
        let end: Double
    }

    private final class DisplayTarget: NSObject {
        weak var overlay: DanmakuOverlayView?

        @objc func tick(_ link: CADisplayLink) {
            overlay?.refresh()
        }
    }

    var timeProvider: (() -> Double?)?
    var videoSizeProvider: (() -> CGSize)?

    private static let preference = "macrife.bilibiliDanmakuEnabled"
    private static let fixedDuration: Double = 4
    private static let crossingDuration: Double = 5
    private var danmakuStyle = DanmakuAppearance.load()

    private(set) var source: BilibiliDanmakuSource?
    private(set) var isEnabled = UserDefaults.standard.object(forKey: preference) as? Bool ?? true
    private var displayLink: CADisplayLink?
    private var loaded: [Int: [DanmakuComment]] = [:]
    private var pending: [Int: Task<Void, Never>] = [:]
    private var retryAfter: [Int: Double] = [:]
    private var currentSegment: Int?
    private var comments: [DanmakuComment] = []
    private var nextIndex = 0
    private var needsRebuild = true
    private var lastTime: Double?
    private var lastRect = CGRect.zero
    private var lastScale: CGFloat = 0
    private var lanes: [Lane] = []
    private var visible: [VisibleComment] = []

    private let canvas = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        wantsLayer = true
        canvas.masksToBounds = true
        canvas.opacity = Float(danmakuStyle.opacityPercent) / 100
        layer?.addSublayer(canvas)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDisplayLink()
    }

    deinit {
        displayLink?.invalidate()
        for task in pending.values { task.cancel() }
    }

    func setSource(_ newSource: BilibiliDanmakuSource?) {
        guard source != newSource else { return }
        source = newSource
        resetLoading()
        updateDisplayLink()
    }

    func toggle() {
        isEnabled.toggle()
        UserDefaults.standard.set(isEnabled, forKey: Self.preference)
        if !isEnabled { resetLoading() }
        updateDisplayLink()
    }

    func applyAppearance(_ updated: DanmakuAppearance) {
        guard danmakuStyle != updated else { return }
        let needsLayout = danmakuStyle.typeface != updated.typeface || danmakuStyle.sizePercent != updated.sizePercent
            || danmakuStyle.speedPercent != updated.speedPercent || danmakuStyle.area != updated.area
        danmakuStyle = updated
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        canvas.opacity = Float(updated.opacityPercent) / 100
        CATransaction.commit()
        if needsLayout { resetPresentation() }
        refresh()
    }

    func resetPresentation() {
        clearVisible()
        lastTime = nil
        needsRebuild = true
    }

    private func resetLoading() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        loaded.removeAll()
        retryAfter.removeAll()
        comments.removeAll()
        currentSegment = nil
        resetPresentation()
    }

    private func updateDisplayLink() {
        guard source != nil, isEnabled, window != nil else {
            displayLink?.invalidate()
            displayLink = nil
            return
        }
        guard displayLink == nil else { return }
        let target = DisplayTarget()
        target.overlay = self
        let link = displayLink(target: target, selector: #selector(DisplayTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func loadSegments(around time: Double) {
        guard let source else { return }
        let last = max(1, Int(ceil(source.duration / BilibiliDanmaku.segmentDuration)))
        let segment = min(last, Int(time / BilibiliDanmaku.segmentDuration) + 1)
        if currentSegment != segment {
            currentSegment = segment
            let keep = Set(max(1, segment - 1)...min(last, segment + 1))
            for (index, task) in pending where !keep.contains(index) {
                task.cancel()
            }
            pending = pending.filter { keep.contains($0.key) }
            loaded = loaded.filter { keep.contains($0.key) }
            retryAfter = retryAfter.filter { keep.contains($0.key) }
            updateCommentList()
        }

        let now = ProcessInfo.processInfo.systemUptime
        for index in [segment, segment + 1, segment - 1] where index > 0 && index <= last {
            guard pending[index] == nil, loaded[index] == nil, now >= (retryAfter[index] ?? 0) else { continue }
            pending[index] = Task { [weak self] in
                let result: Result<[DanmakuComment], Error>
                do { result = .success(try await NetworkMediaSession.loadDanmaku(for: source, segment: index)) }
                catch { result = .failure(error) }
                guard let self, !Task.isCancelled, self.source == source else { return }
                self.pending[index] = nil
                switch result {
                case .success(let entries):
                    self.loaded[index] = entries
                    self.updateCommentList()
                    FilePlaybackTrace.active?.record("danmakuSegment", sequence: index, value: Double(entries.count))
                case .failure:
                    self.retryAfter[index] = ProcessInfo.processInfo.systemUptime + 12
                }
            }
        }
    }

    private func updateCommentList() {
        comments = loaded.keys.sorted().flatMap { loaded[$0] ?? [] }.sorted { $0.time < $1.time }
        needsRebuild = true
    }

    private func clearVisible() {
        for item in visible { item.layer.removeFromSuperlayer() }
        visible.removeAll(keepingCapacity: true)
    }

    private func refresh() {
        guard source != nil, isEnabled else { return }
        guard let time = timeProvider?(), time.isFinite, time >= 0,
              let videoSize = videoSizeProvider?(), videoSize.width > 0, videoSize.height > 0 else {
            if lastTime != nil { resetPresentation() }
            return
        }
        loadSegments(around: time)
        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let size = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        guard size.width > 0, size.height > 0 else { return }
        let rect = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                          width: size.width, height: size.height)
        let backingScale = window?.backingScaleFactor ?? 1
        let rebuild = needsRebuild || rect != lastRect || backingScale != lastScale
            || lastTime.map { time < $0 - 0.08 || time > $0 + 0.5 } ?? true
        guard rebuild || time != lastTime else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        canvas.frame = rect
        let fontSize = min(30, max(13, size.height * 0.035)) * CGFloat(danmakuStyle.sizePercent) / 100
        let laneHeight = ceil(fontSize * 1.65)
        let bottomLanes = min(4, Int(size.height * 0.17 / laneHeight))
        let availableTop = size.height * 0.84 - CGFloat(bottomLanes) * laneHeight - 8
        let topLanes = max(0, min(16, Int(min(size.height * danmakuStyle.area.fraction, availableTop) / laneHeight)))
        let crossingTime = Self.crossingDuration * 100 / Double(danmakuStyle.speedPercent)
        let maxTravelTime = crossingTime * 2
        let velocity = size.width / crossingTime
        if rebuild {
            clearVisible()
            lanes = Array(repeating: Lane(), count: topLanes + bottomLanes)
            nextIndex = firstComment(atOrAfter: time - max(maxTravelTime, Self.fixedDuration))
            needsRebuild = false
        }
        lastTime = time
        lastRect = rect
        lastScale = backingScale

        visible.removeAll {
            guard $0.end <= time else { return false }
            $0.layer.removeFromSuperlayer()
            return true
        }
        while nextIndex < comments.count && comments[nextIndex].time <= time {
            let comment = comments[nextIndex]
            nextIndex += 1
            if comment.time + (comment.mode.moves ? maxTravelTime : Self.fixedDuration) > time {
                add(comment, at: time, size: size, velocity: velocity, fontSize: fontSize,
                    laneHeight: laneHeight, topLanes: topLanes, backingScale: backingScale)
            }
        }

        for item in visible where item.comment.mode.moves {
            let elapsed = CGFloat(max(0, time - item.comment.time))
            let x = item.comment.mode == .scroll
                ? size.width - elapsed * velocity : -item.layer.bounds.width + elapsed * velocity
            item.layer.position = CGPoint(x: x, y: item.y)
        }
    }

    private func firstComment(atOrAfter time: Double) -> Int {
        var low = 0
        var high = comments.count
        while low < high {
            let mid = low + (high - low) / 2
            if comments[mid].time < time { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    private func add(_ comment: DanmakuComment, at time: Double, size: CGSize, velocity: CGFloat,
                     fontSize: CGFloat, laneHeight: CGFloat, topLanes: Int, backingScale: CGFloat) {
        let mode = comment.mode
        let range = mode == .bottom ? topLanes..<lanes.count : 0..<topLanes
        guard let index = range.first(where: { index in
            let lane = lanes[index]
            let available = mode.moves && mode == lane.mode ? lane.nextStart : lane.end
            return comment.time >= available
        }) else { return }

        let scale = min(1.25, max(0.72, CGFloat(comment.fontSize) / 25))
        let color = comment.color
        let textColor = NSColor(srgbRed: CGFloat((color >> 16) & 255) / 255,
                                green: CGFloat((color >> 8) & 255) / 255,
                                blue: CGFloat(color & 255) / 255, alpha: 1)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: danmakuStyle.typeface.font(size: fontSize * scale),
            .foregroundColor: textColor
        ]
        let text = NSAttributedString(string: comment.text, attributes: attributes)
        let measured = text.size()
        let width = min(size.width, ceil(measured.width) + 6)
        let end = comment.time + (mode.moves ? Double((size.width + width) / velocity) : Self.fixedDuration)
        lanes[index].mode = mode
        lanes[index].nextStart = comment.time + Double((width + 16) / velocity)
        lanes[index].end = max(lanes[index].end, end)
        guard end > time else { return }

        let lane = CATextLayer()
        lane.string = text
        lane.contentsScale = backingScale
        lane.shadowColor = (max(color >> 16, (color >> 8) & 255, color & 255) < 72 ? NSColor.white : NSColor.black).cgColor
        lane.shadowOpacity = 0.95
        lane.shadowRadius = 1.5
        lane.shadowOffset = .zero
        lane.shouldRasterize = true
        lane.rasterizationScale = backingScale
        lane.truncationMode = .end
        lane.alignmentMode = .center
        lane.anchorPoint = .zero
        let y = mode == .bottom
            ? size.height * 0.16 + CGFloat(index - topLanes) * laneHeight
            : size.height - 8 - CGFloat(index + 1) * laneHeight
        lane.bounds = CGRect(x: 0, y: 0, width: width, height: ceil(measured.height) + 4)
        lane.position = CGPoint(x: (size.width - width) / 2, y: y)
        canvas.addSublayer(lane)
        visible.append(VisibleComment(comment: comment, layer: lane, y: y, end: end))
        FilePlaybackTrace.active?.record("danmakuVisible", sequence: mode.rawValue, pts: time, value: comment.time)
    }
}
