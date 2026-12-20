import AppKit

/// 液态玻璃（Liquid Glass）外观封装：macOS 26+ 使用系统原生 NSGlassEffectView，
/// 旧系统回退为半透明材质 + 圆角，保证 14+ 仍可运行。
enum Glass {
    static var isAvailable: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// 把 content 包进一块玻璃；返回的视图可直接加入父视图。
    @MainActor
    static func wrapper(around content: NSView, cornerRadius: CGFloat = 14,
                        tint: NSColor? = nil, clear: Bool = false) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.contentView = content
            glass.cornerRadius = cornerRadius
            glass.tintColor = tint
            glass.style = clear ? .clear : .regular
            return glass
        }
        let box = NSVisualEffectView()
        box.material = .popover
        box.blendingMode = .withinWindow
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = cornerRadius
        box.layer?.cornerCurve = .continuous
        box.layer?.masksToBounds = true
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            content.topAnchor.constraint(equalTo: box.topAnchor),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    /// 系统玻璃按钮样式（macOS 26+）；旧系统用普通圆角按钮。
    @MainActor
    static func style(_ button: NSButton, red: Bool = false) {
        if #available(macOS 26.0, *) {
            button.bezelStyle = .glass
            button.controlSize = .regular
        } else {
            button.bezelStyle = .rounded
        }
        if red {
            button.contentTintColor = .systemRed
        }
    }

    /// 面板背景：给窗口内容铺一层玻璃。返回包裹视图（将 content 放进去）。
    @MainActor
    static func panelBackground() -> NSView {
        if #available(macOS 26.0, *) {
            // macOS 26 起，NSWindow 的 .fullSizeContentView + 普通窗口会自动采用
            // 液态玻璃侧栏/工具栏外观；这里用清透背景让画布透出窗口玻璃。
            let v = NSView()
            v.wantsLayer = true
            return v
        }
        let v = NSVisualEffectView()
        v.material = .underWindowBackground
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
}
