import AppKit

/// Draws only the track while retaining NSSlider's keyboard and accessibility actions.
private final class SeekPillCell: NSSliderCell {
    override func draw(withFrame frame: NSRect, in controlView: NSView) {
        let track = NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6)
        NSColor(white: 1, alpha: 0.16).setFill()
        track.fill()

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        track.addClip()
        NSColor(white: 1, alpha: isEnabled ? 1 : 0.45).setFill()
        NSBezierPath.fill(NSRect(x: frame.minX, y: frame.minY,
                                width: frame.width * doubleValue, height: frame.height))
    }
}

final class SeekSlider: NSSlider {
    override class var cellClass: AnyClass? {
        get { SeekPillCell.self }
        set { super.cellClass = newValue }
    }

    var onPreviewValueChanged: ((Double) -> Void)?
    var onEndTracking: ((Double) -> Void)?
    var onHoverChanged: ((Double?) -> Void)?
    private(set) var isScrubbing = false
    private var lastPreviewAt: TimeInterval = 0
    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false
        minValue = 0
        maxValue = 1
        doubleValue = 0
        isContinuous = true
        setAccessibilityLabel(MPText.t("播放进度", "Playback Position"))
        target = self
        action = #selector(commitValue)
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override func alignmentRect(forFrame frame: NSRect) -> NSRect { frame }
    override func frame(forAlignmentRect alignmentRect: NSRect) -> NSRect { alignmentRect }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        hoverArea = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(with: event)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(nil)
    }

    private func value(at position: NSPoint) -> Double {
        guard bounds.width > 0 else { return 0 }
        return max(0, min(1, (position.x - bounds.minX) / bounds.width))
    }

    private func updateHover(with event: NSEvent) {
        let position = convert(event.locationInWindow, from: nil)
        onHoverChanged?(isEnabled && bounds.contains(position) ? value(at: position) : nil)
    }

    // Track the same full width we draw so clicking, dragging, and hovering agree.
    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        window.makeFirstResponder(self)
        isScrubbing = true
        lastPreviewAt = 0
        trackValue(with: event)
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                          until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            trackValue(with: next)
            if next.type == .leftMouseUp { break }
        }
        isScrubbing = false
        commitValue()
    }

    private func trackValue(with event: NSEvent) {
        doubleValue = value(at: convert(event.locationInWindow, from: nil))
        updateHover(with: event)
        guard event.type != .leftMouseUp else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPreviewAt >= 0.12 else { return }
        lastPreviewAt = now
        onPreviewValueChanged?(doubleValue)
    }

    @objc private func commitValue() {
        onEndTracking?(doubleValue)
    }
}

#if USE_FFMPEG
import CoreImage

/// One independent demuxer/decoder, with at most one thumbnail decode in flight.
/// The main thread owns the requested sample and cache. Only the worker touches FFmpeg.
final class SeekThumbnailProvider {
    private struct Sample: Equatable {
        let generation: UInt64
        let url: URL
        let index: Int

        var seconds: Double { Double(index) / 8 }
    }

    var onImage: ((CGImage?, Double) -> Void)?
    private let queue = DispatchQueue(label: "com.macrife.seek-thumbnail", qos: .userInitiated)
    private let decoder = SeekThumbnailDecoder()
    private let cache = NSCache<NSNumber, CGImage>()
    private(set) var url: URL?
    private(set) var generation: UInt64 = 0
    private var requested: Sample?
    private var decoding = false

    init() {
        cache.countLimit = 60
    }

    func setSource(_ url: URL?) {
        self.url = url
        generation &+= 1
        requested = nil
        cache.removeAllObjects()
        queue.async { [decoder] in decoder.close() }
    }

    func request(at seconds: Double?) {
        guard let url, let seconds else {
            requested = nil
            return
        }
        let sample = Sample(generation: generation, url: url, index: Int((seconds * 8).rounded(.down)))
        guard sample != requested else { return }
        requested = sample
        loadRequestedSample()
    }

    private func loadRequestedSample() {
        guard let sample = requested else { return }
        let key = NSNumber(value: sample.index)
        if let image = cache.object(forKey: key) {
            onImage?(image, sample.seconds)
            return
        }
        guard !decoding else { return }
        decoding = true
        queue.async { [weak self, decoder] in
            let image = autoreleasepool { decoder.image(for: sample.url, at: sample.seconds) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.decoding = false
                if sample.generation == self.generation, let image {
                    self.cache.setObject(image, forKey: key)
                }
                if self.requested == sample {
                    self.onImage?(image, sample.seconds)
                } else {
                    self.loadRequestedSample()
                }
            }
        }
    }
}

private final class SeekThumbnailDecoder {
    private var source: MediaFileSource?
    private var decoder: VideoDecoder?
    private lazy var imageContext = CIContext(options: [.cacheIntermediates: false])

    func close() {
        decoder = nil
        source = nil
    }

    func image(for url: URL, at seconds: Double) -> CGImage? {
        do {
            if source?.url != url {
                close()
                let source = try MediaFileSource(url: url)
                guard let parameters = source.codecParameters(at: source.videoStreamIndex) else { return nil }
                decoder = try VideoDecoder(parameters: parameters, timeBase: source.videoTimeBase,
                                           frameRate: source.videoFrameRate,
                                           isMTSOrInterlacedHint: source.isMTSOrInterlacedHint,
                                           rebuildTimeline: source.videoTimestampsAreDecodeOrder,
                                           threadCount: 2)
                self.source = source
            }
            guard let source, let decoder else { return nil }
            guard source.seek(to: seconds) >= 0 || seconds == 0 else { return nil }
            decoder.reset()

            // Decode forward from the keyframe to the frame covering the requested time.
            var previous: DecodedVideoFrame?
            for _ in 0..<4096 {
                let packet = source.readNextPacket()
                if let packet, packet.index != source.videoStreamIndex { continue }
                for frame in try decoder.decode(packet: packet?.packet, deinterlaceMode: .off) {
                    if frame.pts >= seconds {
                        return thumbnail(from: frame.pts == seconds ? frame : previous ?? frame)
                    }
                    previous = frame
                }
                if packet == nil { break }
            }
            return previous.flatMap(thumbnail(from:))
        } catch {
            close()
            return nil
        }
    }

    private func thumbnail(from frame: DecodedVideoFrame) -> CGImage? {
        let image = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let scale = min(1, 352 / max(image.extent.width, image.extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return imageContext.createCGImage(scaled, from: scaled.extent)
    }
}
#endif

final class SeekPreviewView: NSView {
    static let previewWidth: CGFloat = 176
    private static let previewHeight: CGFloat = 124

    private let imageView = NSImageView()
    private let timeLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.09, alpha: 0.98).cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1, alpha: 0.18).cgColor
        layer?.masksToBounds = true

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        timeLabel.textColor = .white
        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        addSubview(timeLabel)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.previewWidth),
            heightAnchor.constraint(equalToConstant: Self.previewHeight),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24),
            timeLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            timeLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func setTime(_ seconds: Double) {
        timeLabel.stringValue = TimeFormat.clock(seconds)
    }

    func setImage(_ image: CGImage?) {
        imageView.image = image.map { NSImage(cgImage: $0, size: .zero) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
