import AppKit

/// 红色大胶囊录制按钮：圆角胶囊、红色填充，录制中变为深色「停止」样式。
@MainActor
final class RecordCapsuleButton: NSButton {
    var isRecordingState = false {
        didSet {
            title = isRecordingState ? "■ 停止" : "● 录制"
            needsDisplay = true
        }
    }
    var elapsedSeconds: Int = 0 {
        didSet { if isRecordingState { needsDisplay = true } }
    }

    private var hovering = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = "● 录制"
        font = .systemFont(ofSize: 14, weight: .semibold)
        setButtonType(.momentaryPushIn)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let t = (title as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 14, weight: .semibold)])
        return NSSize(width: max(118, t.width + 40), height: 42)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        let baseColor: NSColor
        if isRecordingState {
            baseColor = NSColor(calibratedRed: 0.80, green: 0.16, blue: 0.16, alpha: 1)
        } else {
            baseColor = NSColor(calibratedRed: 0.90, green: 0.22, blue: 0.20, alpha: 1)
        }
        let fill = (isHighlighted ? baseColor.blended(withFraction: 0.18, of: .black) ?? baseColor
                                  : (hovering ? baseColor.blended(withFraction: 0.10, of: .white) ?? baseColor : baseColor))
        fill.setFill()
        path.fill()

        // 顶部高光描边，呈现胶囊质感
        NSColor.white.withAlphaComponent(0.20).setStroke()
        path.lineWidth = 1
        path.stroke()

        let text = (isRecordingState ? "■ 停止  " + String(format: "%02d:%02d", elapsedSeconds / 60, elapsedSeconds % 60) : "● 录制") as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = text.size(withAttributes: attrs)
        let textRect = NSRect(x: bounds.midX - size.width / 2,
                              y: bounds.midY - size.height / 2,
                              width: size.width, height: size.height)
        text.draw(in: textRect, withAttributes: attrs)
    }
}
