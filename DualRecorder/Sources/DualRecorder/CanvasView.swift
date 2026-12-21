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
        // 命中门控看「实际选中的相机」：sources.cameras 是可用设备列表，
        // 机器自带摄像头时它恒非空，会导致「不使用摄像头」时隐形画中画仍可拖。
        guard let engine, engine.layout == .pip || engine.layout == .cameraFull,
              !engine.selectedCameraID.isEmpty else { return nil }
        let state = PiPPosition.current(at: time)
        // 拖拽几何按「视频输入源分辨率 letterbox 进视图后的区域」重映射：
        // 合成输出画布跟随源分辨率，预览用 resizeAspect 显示会产生黑边，
        // 命中矩形与归一化都必须叠加黑边区域的原点偏移，否则和实际显示位置错位。
        let frame = compositedFrame()
        guard frame.width > 0, frame.height > 0 else { return nil }
        let range = PiPPosition.availableRange(scale: PiPPosition.widthScale, canvasSize: frame.size)
        let x = frame.minX + range.minX + (range.maxX - range.minX) * min(max(state.position.x, 0), 1)
        let y = frame.minY + range.maxY - (range.maxY - range.minY) * min(max(state.position.y, 0), 1)
        let w = frame.width * PiPPosition.widthScale
        let minX = frame.minX + range.minX
        let maxX = frame.minX + range.maxX
        let minY = frame.minY + range.minY
        let maxY = frame.minY + range.maxY
        return (CGRect(x: x, y: y, width: w, height: w * 9/16), minX, maxX, minY, maxY)
    }

    /// 合成输出在视图里实际占的区域：AVSampleBufferDisplayLayer 用 resizeAspect 显示，
    /// 输出画布（跟随源分辨率）与视图宽高比不同时会 letterbox。拖拽命中与归一化必须
    /// 基于这个区域，否则输入分辨率/宽高比一变，拖拽位置就和实际显示位置错位。
    private func compositedFrame() -> CGRect {
        let b = bounds
        guard let engine, b.width > 0, b.height > 0 else { return b }
        let (ow, oh) = engine.outputSize()
        guard ow > 0, oh > 0 else { return b }
        let scale = min(b.width / CGFloat(ow), b.height / CGFloat(oh))
        let w = CGFloat(ow) * scale
        let h = CGFloat(oh) * scale
        return CGRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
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
        let frameSize = compositedFrame().size
        if let corner = PiPPosition.nearestSnapCorner(position: PiPPosition.normalized,
                                                      widthScale: PiPPosition.widthScale, canvasSize: frameSize, threshold: 44) {
            PiPPosition.applySnap(corner: corner, canvasSize: frameSize)
        } else {
            PiPPosition.clearSnap()
        }
        PiPPosition.isDragging = false
    }

    override func mouseMoved(with event: NSEvent) {
        if let layout = pipLayout(), layout.rect.contains(convert(event.locationInWindow, from: nil)) {
            NSCursor.openHand.set()
        } else {
            // .set() 替换式光标不会自动恢复：离开小窗必须显式换回箭头，
            // 否则手套会残留在可拖拽区域外。
            NSCursor.arrow.set()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
}
