import AppKit
import AVFoundation

/// 预览直接显示合成后的完整画面；只支持移动画中画，尺寸固定由合成器控制。
final class CanvasView: NSView {
    static weak var shared: CanvasView?
    private let displayLayer = AVSampleBufferDisplayLayer()
    private let placeholder = NSTextField(labelWithString: "⌘ 选择屏幕与摄像头源后，这里会显示合成预览")
    weak var engine: Engine?
    private var dragging = false
    private var dragOffset: CGPoint = .zero
    private var edgeTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        CanvasView.shared = self
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
        playableDisplayFrame()
        placeholder.textColor = .secondaryLabelColor
        placeholder.font = .systemFont(ofSize: 15)
        placeholder.alignment = .center
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
    var placeholderVisible: Bool {
        get { !placeholder.isHidden }
        set { placeholder.isHidden = !newValue }
    }

    private func playableDisplayFrame() {
        displayLayer.frame = bounds
        if displayLayer.status == .failed { displayLayer.flushAndRemoveImage() }
    }

    override func layout() {
        super.layout()
        playableDisplayFrame()
    }

    func enqueue(_ pixelBuffer: CVPixelBuffer) {
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMTime(value: CMTimeValue(CACurrentMediaTime() * 30), timescale: 30),
                                        decodeTimeStamp: .invalid)
        var formatDesc: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                           formatDescriptionOut: &formatDesc) == noErr,
              let fmt = formatDesc else { return }
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                 dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                                                 formatDescription: fmt, sampleTiming: &timing,
                                                 sampleBufferOut: &sb) == noErr, let buffer = sb else { return }
        displayLayer.enqueue(buffer)
        placeholder.isHidden = true
    }

    /// PiP 命中区域是合成器实际绘制的相机画面，只允许移动，不绘制额外的窗口轮廓。
    private func pipLayout(at time: CFTimeInterval? = nil) -> (rect: CGRect, minX: CGFloat, maxX: CGFloat, minY: CGFloat, maxY: CGFloat)? {
        guard let engine, engine.layout == .pip || engine.layout == .cameraFull else { return nil }
        let state = PiPPosition.current(at: time)
        let canvas = bounds
        guard canvas.width > 0, canvas.height > 0 else { return nil }
        let range = PiPPosition.availableRange(scale: PiPPosition.widthScale, canvasSize: canvas.size)
        let x = range.minX + (range.maxX - range.minX) * min(max(state.position.x, 0), 1)
        let y = range.maxY - (range.maxY - range.minY) * min(max(state.position.y, 0), 1)
        let w = canvas.width * PiPPosition.widthScale
        return (CGRect(x: x, y: y, width: w, height: w * 9/16), range.minX, range.maxX, range.minY, range.maxY)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let layout = pipLayout(), layout.rect.contains(point) else { return }
        dragging = true
        PiPPosition.isDragging = true
        dragOffset = CGPoint(x: point.x - layout.rect.minX, y: point.y - layout.rect.minY)
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let layout = pipLayout() else { return }
        let point = convert(event.locationInWindow, from: nil)
        let x = min(max(point.x - dragOffset.x, layout.minX), layout.maxX)
        let y = min(max(point.y - dragOffset.y, layout.minY), layout.maxY)
        let nx = layout.maxX > layout.minX ? (x - layout.minX) / (layout.maxX - layout.minX) : 0
        let ny = layout.maxY > layout.minY ? (layout.maxY - y) / (layout.maxY - layout.minY) : 0
        PiPPosition.follow(target: CGPoint(x: nx, y: ny), time: event.timestamp)
        edgeTimer?.invalidate()
        let timer = Timer(timeInterval: 1/60, repeats: true) { [weak self] _ in
            guard let self, PiPPosition.isAnimating() else {
                self?.edgeTimer?.invalidate(); self?.edgeTimer = nil; return
            }
            _ = PiPPosition.current()
        }
        RunLoop.main.add(timer, forMode: .common)
        edgeTimer = timer
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        NSCursor.pop()
        // 沿用按松手时目标位置的吸附阈值，尺寸保持固定。
        if let corner = PiPPosition.nearestSnapCorner(position: PiPPosition.normalized,
                                                      widthScale: PiPPosition.widthScale, canvasSize: bounds.size, threshold: 44) {
            PiPPosition.applySnap(corner: corner, canvasSize: bounds.size)
        } else {
            PiPPosition.clearSnap()
        }
        PiPPosition.isDragging = false
    }

    override func mouseMoved(with event: NSEvent) {
        if let layout = pipLayout(), layout.rect.contains(convert(event.locationInWindow, from: nil)) {
            NSCursor.openHand.set()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
}
