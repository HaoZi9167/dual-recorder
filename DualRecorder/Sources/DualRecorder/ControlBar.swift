import AppKit

/// 底部控制条：源选择、布局、输出设置、音频输入、录制按钮。
///
/// 渲染注意（macOS 27 实测）：本窗口里 NSStackView + 原生控件（NSPopUpButton /
/// NSTextField / 乃至嵌套自绘视图）组合会出现「AX 有坐标、像素不画」或整体布局
/// 塌缩（连自绘录制胶囊都消失）。因此底栏改为**单一自绘 NSView**：
/// 所有列、下拉框、胶囊按钮、电平表都在 drawRect 里画，mouseDown 做命中测试，
/// 菜单仍用 NSMenu.popUp 弹出，动作选择器与菜单栏共用同一套逻辑。
@MainActor
final class ControlBar: NSView {
    weak var engine: Engine?

    // 命中类型
    private enum Kind: Int { case screen, camera, audio, layout, output, record, pause }

    // 列标题与当前选项
    private var currentScreenTitle = "选择输入源…"
    private var currentCameraTitle = "不使用摄像头"
    private var currentAudioTitle = "不使用麦克风"
    private var currentSourceSelection = ""
    private var currentCameraSelection = ""
    private var currentMicSelection: String?
    private var currentMirrorState = true

    // 菜单（popUp 弹出用）
    private var screenMenu: NSMenu?
    private var cameraMenu: NSMenu?
    private var audioMenu: NSMenu?
    private var layoutMenu: NSMenu?
    private var outputMenu: NSMenu?

    // 启用状态（录制中部分禁用）
    private var screenEnabled = true
    private var cameraEnabled = true
    private var audioEnabled = true
    private var outputEnabled = true

    // 录制态
    private var recording = false
    private var paused = false
    private var elapsedSeconds = 0
    private var micLevel: Float = 0
    private var mixText: String?
    private var timer: Timer?
    private var recordStart = Date()

    // 签名去抖
    private var frameSourceSignature = ""
    private var frameOutputSignature = ""
    private var frameAudioSignature = ""
    private var frameCameraSignature = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        heightAnchor.constraint(equalToConstant: 63).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 布局（纯计算，不用 Auto Layout 子视图）

    private struct Column {
        var kind: Kind
        var caption: String
        var title: String
        var rect: NSRect
        var enabled: Bool
    }

    private static func captionWidth(_ s: String) -> CGFloat {
        let size = (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)])
        return ceil(size.width)
    }

    private static func titleWidth(_ s: String) -> CGFloat {
        let size = (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
        return ceil(size.width)
    }

    private func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { min(max(v, lo), hi) }

    /// 计算五个下拉列 + 暂停 + 录制胶囊的矩形。
    private func computeColumns() -> (cols: [Column], record: NSRect, pause: NSRect?) {
        let W = bounds.width
        let H = bounds.height
        let fieldH: CGFloat = 26
        let fieldY: CGFloat = 10
        let spacing: CGFloat = 8
        let inset: CGFloat = 18
        let recordW: CGFloat = 145

        var widths: [CGFloat] = [
            clamp(Self.titleWidth(currentScreenTitle) + 46, 170, 420),
            clamp(Self.titleWidth(currentCameraTitle) + 46, 120, 200),
            clamp(Self.titleWidth(currentAudioTitle) + 46, 178, 238),
            clamp(Self.titleWidth(layoutTitle) + 46, 140, 200),
            clamp(Self.titleWidth(outputTitle) + 46, 120, 180),
        ]
        let pauseW: CGFloat = recording ? 34 : 0
        let mixW: CGFloat = mixText != nil ? 130 : 0
        // 右起固定：录制胶囊贴右内边距
        let recordRect = NSRect(x: W - inset - recordW, y: 8, width: recordW, height: 42)
        // 左侧可用宽度（含间隔）
        let rightLimit = recordRect.minX - spacing
        var total = widths.reduce(0, +) + spacing * CGFloat(widths.count - 1)
        if pauseW > 0 { total += spacing + pauseW }
        if mixW > 0 { total += spacing + mixW }
        // 超宽时按顺序压缩屏幕/音频列（其余保持 min）
        let mins: [CGFloat] = [170, 120, 178, 140, 120]
        var overflow = (inset + total + spacing) - rightLimit
        if overflow > 0 {
            let order = [0, 2, 1, 3, 4]
            for i in order {
                guard overflow > 0 else { break }
                let room = widths[i] - mins[i]
                if room > 0 {
                    let cut = min(room, overflow)
                    widths[i] -= cut
                    overflow -= cut
                }
            }
        }
        var x = inset
        let captions = ["输入源", "摄像头", "音频输入", "布局", "输出设置"]
        let kinds: [Kind] = [.screen, .camera, .audio, .layout, .output]
        let titles = [currentScreenTitle, currentCameraTitle, currentAudioTitle, layoutTitle, outputTitle]
        var enableds = [screenEnabled, cameraEnabled, audioEnabled, true, outputEnabled]
        var cols: [Column] = []
        for i in 0..<5 {
            cols.append(Column(kind: kinds[i], caption: captions[i], title: titles[i],
                               rect: NSRect(x: x, y: fieldY, width: widths[i], height: fieldH),
                               enabled: enableds[i]))
            x += widths[i] + spacing
        }
        _ = enableds
        var pauseRect: NSRect?
        if pauseW > 0 {
            pauseRect = NSRect(x: x - spacing + spacing - pauseW - spacing, y: fieldY, width: pauseW, height: fieldH)
            pauseRect = NSRect(x: recordRect.minX - spacing - pauseW, y: fieldY, width: pauseW, height: fieldH)
        }
        return (cols, recordRect, pauseRect)
    }

    private var layoutTitle: String { engine?.layout.menuName ?? "选择布局…" }
    private var outputTitle: String { layoutOutputTitle }
    private var layoutOutputTitle: String {
        let r = engine?.resOption ?? OutputSettingStore.current.res
        let f = engine?.frameRate ?? OutputSettingStore.current.fps
        return OutputSetting(res: r, fps: f).menuName
    }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        let (cols, recordRect, pauseRect) = computeColumns()
        let H = bounds.height
        let capH: CGFloat = 14
        let capY: CGFloat = 39

        for col in cols {
            // 标签
            drawText(col.caption, font: .systemFont(ofSize: 11),
                     color: NSColor(white: 0.45, alpha: 1),
                     rect: NSRect(x: col.rect.minX, y: capY, width: Self.captionWidth(col.caption) + 24, height: capH))
            // 字段框
            let path = NSBezierPath(roundedRect: col.rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            (col.enabled ? NSColor.white : NSColor(white: 0.96, alpha: 1)).setFill()
            path.fill()
            NSColor(white: 0.82, alpha: 1).setStroke()
            path.lineWidth = 1
            path.stroke()
            drawText(col.title, font: .systemFont(ofSize: 12),
                     color: col.enabled ? NSColor.black : NSColor(white: 0.65, alpha: 1),
                     rect: col.rect.insetBy(dx: 10, dy: 4))
            // 下箭头
            let cx = col.rect.maxX - 16
            let chevron = NSBezierPath()
            chevron.move(to: NSPoint(x: cx, y: col.rect.midY + 2))
            chevron.line(to: NSPoint(x: cx + 5, y: col.rect.midY - 3))
            chevron.line(to: NSPoint(x: cx + 10, y: col.rect.midY + 2))
            (col.enabled ? NSColor(white: 0.45, alpha: 1) : NSColor(white: 0.65, alpha: 1)).setStroke()
            chevron.lineWidth = 1.5
            chevron.lineCapStyle = .round
            chevron.lineJoinStyle = .round
            chevron.stroke()
        }

        // 麦克风电平表：音频列标签右侧横条（录制中可见）
        if recording, let audioCol = cols.first(where: { $0.kind == .audio }) {
            let meterX = audioCol.rect.minX + Self.captionWidth(audioCol.caption) + 8
            let meterRect = NSRect(x: meterX, y: capY + 5, width: 60, height: 5)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: meterRect, xRadius: 2.5, yRadius: 2.5).fill()
            let w = meterRect.width * CGFloat(min(max(micLevel, 0), 1))
            if w > 1 {
                (micLevel > 0.85 ? NSColor.systemOrange : NSColor.systemGreen).setFill()
                NSBezierPath(roundedRect: NSRect(x: meterRect.minX, y: meterRect.minY, width: w, height: meterRect.height),
                             xRadius: 2.5, yRadius: 2.5).fill()
            }
        }

        // 混音进度文字
        if let mixText, let pauseRect {
            drawText(mixText, font: .systemFont(ofSize: 11), color: NSColor(white: 0.45, alpha: 1),
                     rect: NSRect(x: pauseRect.minX - 8 - 130, y: 10, width: 130, height: 26), center: true)
        }

        // 暂停按钮
        if let pauseRect {
            let path = NSBezierPath(roundedRect: pauseRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            NSColor(white: 0.92, alpha: 1).setFill()
            path.fill()
            drawText(paused ? "▶" : "⏸", font: .systemFont(ofSize: 13), color: NSColor.labelColor,
                     rect: pauseRect, center: true)
        }

        // 录制胶囊
        drawRecordCapsule(recordRect)
    }

    private func drawRecordCapsule(_ rect: NSRect) {
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSColor(red: 0.93, green: 0.28, blue: 0.23, alpha: 1).setFill()
        path.fill()
        let label: String
        if recording {
            let s = elapsedSeconds
            label = String(format: "%02d:%02d", s / 60, s % 60)
        } else {
            label = "录制"
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (label as NSString).size(withAttributes: attrs)
        let dotR: CGFloat = 4.5
        let gap: CGFloat = 8
        let totalW = dotR * 2 + gap + size.width
        let startX = rect.midX - totalW / 2
        // 白点（录制中改成实心方块更直观？保持圆点 + 计时）
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: startX, y: rect.midY - dotR, width: dotR * 2, height: dotR * 2)).fill()
        (label as NSString).draw(at: NSPoint(x: startX + dotR * 2 + gap, y: rect.midY - size.height / 2), withAttributes: attrs)
    }

    /// 点式绘制文字（rect 式 draw(in:) 在本窗口合成不可靠，胶囊按钮的点式一直正常）。
    private func drawText(_ s: String, font: NSFont, color: NSColor, rect: NSRect, center: Bool = false) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let ns = s as NSString
        let size = ns.size(withAttributes: attrs)
        // 超宽手动截断加省略号
        var shown = s
        if size.width > rect.width {
            let maxW = rect.width - 12
            let nsCut = s as NSString
            var len = nsCut.length
            while len > 0 {
                let w = (nsCut.substring(to: len) as NSString).size(withAttributes: attrs).width
                if w <= maxW { break }
                len -= 1
            }
            shown = nsCut.substring(to: len) + "…"
        }
        let shownSize = (shown as NSString).size(withAttributes: attrs).width
        let x = center ? rect.midX - shownSize / 2 : rect.minX
        let y = rect.midY - size.height / 2
        (shown as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
    }

    // MARK: - 命中测试

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let (cols, recordRect, pauseRect) = computeColumns()
        for col in cols where col.rect.contains(p) {
            guard col.enabled else { return }
            switch col.kind {
            case .screen: popMenu(screenMenu, at: col.rect)
            case .camera: popMenu(cameraMenu, at: col.rect)
            case .audio: popMenu(audioMenu, at: col.rect)
            case .layout: popMenu(layoutMenu, at: col.rect)
            case .output: popMenu(outputMenu, at: col.rect)
            case .record, .pause: break
            }
            return
        }
        if recordRect.contains(p) {
            toggleRecording()
            return
        }
        if let pauseRect, pauseRect.contains(p) {
            pauseToggled()
        }
    }

    private func popMenu(_ menu: NSMenu?, at rect: NSRect) {
        guard let menu else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: -4), in: self)
    }

    // MARK: - 菜单构建

    func rebuildMenus() {
        guard let engine else { return }
        let sources = engine.sources
        rebuildLayoutMenu()
        let signature = SourceCatalog.snapshot(sources)
        if signature != frameSourceSignature || currentSourceSelection != engine.selectedSourceID {
            frameSourceSignature = signature
            rebuildScreenMenu()
        }
        let audioSignature = "\(engine.captureSystemAudio)|\(engine.micInputID ?? "")" + sources.mics.map(\.description).joined(separator: "\u{1F}")
        if audioSignature != frameAudioSignature {
            frameAudioSignature = audioSignature
            rebuildAudioMenu()
        }
        let outputSignature = "\(engine.resOption.rawValue)|\(engine.frameRate)|\(ExportPath.directory.path)"
        if outputSignature != frameOutputSignature { frameOutputSignature = outputSignature; rebuildOutputMenu() }
        syncSelectionTitles()
        needsDisplay = true
    }

    private func rebuildScreenMenu() {
        guard let engine else { return }
        let sources = engine.sources
        let screenMenu = NSMenu(title: "屏幕 / 设备")
        screenMenu.autoenablesItems = false
        let titleItem = NSMenuItem(title: currentScreenTitle, action: nil, keyEquivalent: "")
        titleItem.isEnabled = true
        screenMenu.addItem(titleItem)
        func addScreenSection(_ title: String) {
            if !screenMenu.items.contains(where: { !$0.isSeparatorItem }) { screenMenu.addItem(.separator()) }
            let item = NSMenuItem.sectionHeader(title: title)
            item.isEnabled = false
            screenMenu.addItem(item)
        }
        func addScreenEntry(_ title: String, _ id: String) {
            let item = NSMenuItem(title: title, action: #selector(screenItemPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            screenMenu.addItem(item)
        }
        let deviceScreens = sources.deviceScreens
        let deviceWindows = sources.deviceWindows
        if sources.screens.isEmpty && sources.windows.isEmpty {
            let hint = NSMenuItem(title: "⚠️ 未检测到屏幕/窗口 — 请在「系统设置 → 隐私与安全性 → 屏幕录制」中授权本应用，将自动刷新", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            screenMenu.addItem(hint)
        }
        let muxed = sources.muxedDevices
        let showDeviceSection = !deviceScreens.isEmpty || !deviceWindows.isEmpty || !muxed.isEmpty
        if showDeviceSection {
            addScreenSection("连接的设备")
            for d in muxed { addScreenEntry(d.name, "muxed:\(d.id)") }
            for d in deviceScreens { addScreenEntry("\(d.name)  \(d.width)×\(d.height)", "screen:\(d.id)") }
            for w in deviceWindows { addScreenEntry(w.name, "window:\(w.id)") }
        }
        addScreenSection("显示器")
        for s in sources.screens where !deviceScreens.contains(where: { $0.id == s.id }) {
            addScreenEntry("\(s.name)  \(s.width)×\(s.height)", "screen:\(s.id)")
        }
        addScreenSection("窗口")
        for w in sources.windows where !deviceWindows.contains(where: { $0.id == w.id }) {
            addScreenEntry(w.name, "window:\(w.id)")
        }
        self.screenMenu = screenMenu

        let camMenu = NSMenu(title: "摄像头")
        camMenu.autoenablesItems = false
        let camTitleItem = NSMenuItem(title: currentCameraTitle, action: nil, keyEquivalent: "")
        camTitleItem.isEnabled = true
        camMenu.addItem(camTitleItem)
        let noneCam = NSMenuItem(title: "不使用摄像头", action: #selector(camItemPicked(_:)), keyEquivalent: "")
        noneCam.target = self
        noneCam.representedObject = ""
        noneCam.state = engine.selectedCameraID.isEmpty ? .on : .off
        camMenu.addItem(noneCam)
        for c in sources.cameras where !c.isDevice {
            let item = NSMenuItem(title: c.name, action: #selector(camItemPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "camera:\(c.id)"
            camMenu.addItem(item)
        }
        for c in sources.deviceCameras {
            let item = NSMenuItem(title: c.name, action: #selector(camItemPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "camera:\(c.id)"
            camMenu.addItem(item)
        }
        camMenu.addItem(.separator())
        let mirrorMenuHeader = NSMenuItem.sectionHeader(title: "镜像摄像头")
        mirrorMenuHeader.isEnabled = false
        camMenu.addItem(mirrorMenuHeader)
        let mirrorItem = NSMenuItem(title: "开启水平镜像", action: #selector(toggleMirrorFromMenu(_:)), keyEquivalent: "")
        mirrorItem.target = self
        mirrorItem.state = currentMirrorState ? .on : .off
        mirrorItem.isEnabled = cameraEnabled
        camMenu.addItem(mirrorItem)
        let camListSig = camMenu.items.map(\.title).joined(separator: "\u{1F}") + engine.selectedCameraID + "\(currentMirrorState)"
        if camListSig != frameCameraSignature {
            frameCameraSignature = camListSig
            self.cameraMenu = camMenu
        }
    }

    /// 为分段选单创建独立动作：菜单标题不触发，真实项目直接执行自己的动作。
    private func addChoice(in menu: NSMenu, title: String, object: Any, action: Selector, marked: Bool = false) {
        let it = NSMenuItem(title: marked ? "✓ \(title)" : title, action: action, keyEquivalent: "")
        it.target = self
        it.representedObject = object
        menu.addItem(it)
    }

    private func addHeader(in menu: NSMenu, title: String) {
        if menu.items.contains(where: { !$0.isSeparatorItem }) { menu.addItem(.separator()) }
        let header = NSMenuItem.sectionHeader(title: title)
        header.isEnabled = false
        menu.addItem(header)
    }

    private func rebuildOutputMenu() {
        let saved = OutputSetting(res: engine?.resOption ?? OutputSettingStore.current.res,
                                  fps: engine?.frameRate ?? OutputSettingStore.current.fps)
        let m = NSMenu(title: "输出设置")
        let title = NSMenuItem(title: saved.menuName, action: nil, keyEquivalent: "")
        title.isEnabled = true
        m.addItem(title)
        addHeader(in: m, title: "视频编码")
        for codec in VideoCodec.allCases {
            addChoice(in: m, title: codec.menuName, object: codec, action: #selector(pickCodec(_:)),
                      marked: codec == OutputSettingStore.codec)
        }
        addHeader(in: m, title: "分辨率")
        for r in ResOption.allCases {
            addChoice(in: m, title: r.menuName, object: r, action: #selector(pickResolution(_:)), marked: r == saved.res)
        }
        addHeader(in: m, title: "帧率")
        for f in [30, 60] {
            addChoice(in: m, title: "\(f) fps", object: f, action: #selector(pickFrameRate(_:)), marked: f == saved.fps)
        }
        addHeader(in: m, title: "输出目录")
        let choose = NSMenuItem(title: "选择输出目录…", action: #selector(chooseExportDirectory), keyEquivalent: "")
        choose.target = self
        m.addItem(choose)
        let open = NSMenuItem(title: "在访达中打开输出目录", action: #selector(revealExportDirectory), keyEquivalent: "")
        open.target = self
        m.addItem(open)
        outputMenu = m
    }

    @objc private func chooseExportDirectory() {
        (NSApp.delegate as? AppDelegate)?.mainWindowController?.openSettings()
    }
    @objc private func revealExportDirectory() {
        try? FileManager.default.createDirectory(at: ExportPath.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(ExportPath.directory)
    }

    private func rebuildAudioMenu() {
        guard let engine else { return }
        if engine.micInputID != currentMicSelection {
            currentMicSelection = engine.micInputID
            if let id = engine.micInputID,
               let selected = engine.sources.mics.first(where: { $0.id == id }) {
                currentAudioTitle = (selected.isDevice ? "📱 " : "") + selected.name
            } else {
                currentAudioTitle = "不使用麦克风"
            }
        }
        let m = NSMenu(title: "音频输入")
        let title = NSMenuItem(title: currentAudioTitle, action: nil, keyEquivalent: "")
        title.isEnabled = true
        m.addItem(title)
        addHeader(in: m, title: "麦克风")
        addChoice(in: m, title: "不使用麦克风", object: "", action: #selector(pickMic(_:)), marked: engine.micInputID == nil)
        for item in engine.sources.mics {
            addChoice(in: m, title: item.name, object: item.id, action: #selector(pickMic(_:)), marked: item.id == engine.micInputID)
        }
        addHeader(in: m, title: "系统音频")
        let toggle = NSMenuItem(title: "录制系统音频", action: #selector(pickSystemAudio(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.state = engine.captureSystemAudio ? .on : .off
        m.addItem(toggle)
        audioMenu = m
    }

    /// 底栏布局菜单：分组小标题 + 录制中组内可切。
    private func rebuildLayoutMenu() {
        guard let engine else { return }
        let m = NSMenu()
        m.autoenablesItems = false
        var lastSection: LayoutSection?
        for mode in LayoutMode.allCases {
            if mode.section != lastSection {
                if lastSection != nil { m.addItem(.separator()) }
                m.addItem(NSMenuItem.sectionHeader(title: mode.section == .pip ? "画中画" : "分屏"))
                lastSection = mode.section
            }
            let it = NSMenuItem(title: mode.menuName, action: #selector(layoutItemPicked(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = mode
            it.state = engine.layout == mode ? .on : .off
            it.isEnabled = !engine.isRecording || mode.section == engine.layout.section
            m.addItem(it)
        }
        layoutMenu = m
    }

    // MARK: - 动作

    @objc private func screenItemPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        currentSourceSelection = id
        currentScreenTitle = sender.title
        screenMenu?.items.first?.title = sender.title
        engine?.selectScreen(parse(id))
        needsDisplay = true
    }

    @objc private func camItemPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        currentCameraTitle = sender.title
        cameraMenu?.items.first?.title = sender.title
        engine?.selectCamera(extractID(id))
        engine?.startCaptureSessionIfNeeded()
        needsDisplay = true
    }

    @objc private func pickMic(_ sender: NSMenuItem) {
        guard let engine, let raw = sender.representedObject as? String else { return }
        let id = extractID(raw)
        engine.selectMic(id.isEmpty ? nil : id)
        currentMicSelection = id.isEmpty ? nil : id
        engine.startCaptureSessionIfNeeded()
        let selected = sender.title.replacingOccurrences(of: "✓ ", with: "")
        currentAudioTitle = id.isEmpty ? "不使用麦克风" : selected
        rebuildAudioMenu()
        needsDisplay = true
    }

    @objc private func layoutItemPicked(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? LayoutMode else { return }
        guard mode.section == engine?.layout.section || engine?.isRecording == false else { return }
        engine?.layout = mode
        rebuildMenus()
    }

    func statusPickCodec(_ codec: VideoCodec) {
        OutputSettingStore.codec = codec
        rebuildMenus()
    }

    @objc private func pickCodec(_ sender: NSMenuItem) {
        guard let codec = sender.representedObject as? VideoCodec else { return }
        OutputSettingStore.codec = codec
        rebuildMenus()
    }

    @objc private func pickResolution(_ sender: NSMenuItem) {
        guard let r = sender.representedObject as? ResOption else { return }
        applyOutputSetting(OutputSetting(res: r, fps: OutputSettingStore.current.fps), engine: engine)
    }

    @objc private func pickFrameRate(_ sender: NSMenuItem) {
        guard let fps = sender.representedObject as? Int else { return }
        applyOutputSetting(OutputSetting(res: OutputSettingStore.current.res, fps: fps), engine: engine)
    }

    private func applyOutputSetting(_ setting: OutputSetting, engine: Engine?) {
        guard let engine else { return }
        engine.resOption = setting.res
        engine.frameRate = setting.fps
        OutputSettingStore.current = setting
        rebuildOutputMenu()
        if !engine.isRecording {
            engine.updateRenderRate()
            if let source = engine.capturer.currentSource { engine.selectScreen(source) }
        }
        needsDisplay = true
    }

    @objc private func pickSystemAudio(_ sender: NSMenuItem) {
        guard let engine else { return }
        engine.setSystemAudioEnabled(!engine.captureSystemAudio)
        rebuildAudioMenu()
    }

    @objc private func toggleMirrorFromMenu(_ sender: NSMenuItem) {
        guard let engine else { return }
        currentMirrorState.toggle()
        engine.mirrorCamera = currentMirrorState
        frameCameraSignature = ""
        rebuildMenus()
    }

    /// 供快捷键等外部调用
    func recordButtonClicked() {
        toggleRecording()
    }

    private func toggleRecording() {
        guard let engine else { return }
        if engine.isRecording {
            engine.stopRecording()
            return
        }
        if !engine.hasAnySource {
            showToast("还没选屏幕或摄像头，先在「输入源 / 摄像头」菜单里选一个")
            return
        }
        let (block, warn) = engine.preflight()
        if !block.isEmpty {
            let alert = NSAlert()
            alert.messageText = "还不能开始录制"
            alert.informativeText = (block + (warn.map { [$0] } ?? [])).joined(separator: "\n")
            alert.runModal()
            return
        }
        let url = MainWindowController.defaultOutputURL()
        do {
            try engine.startRecording(to: url)
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    private func repID(_ s: String) -> String {
        for prefix in ["screen:", "window:", "muxed:", "camera:"] where s.hasPrefix(prefix) {
            return String(s.dropFirst(prefix.count))
        }
        return s
    }

    private func syncSelectionTitles() {
        guard let engine else { return }
        if engine.selectedSourceID != currentSourceSelection {
            currentSourceSelection = engine.selectedSourceID
            if let item = screenMenu?.items.first(where: { repID($0.representedObject as? String ?? "") == engine.selectedSourceID }),
               !engine.selectedSourceID.isEmpty {
                currentScreenTitle = item.title
            } else {
                currentScreenTitle = "选择输入源…"
            }
        }
        screenMenu?.items.first?.title = currentScreenTitle
        for it in screenMenu?.items ?? [] where it.action == #selector(screenItemPicked(_:)) {
            it.state = repID(it.representedObject as? String ?? "") == engine.selectedSourceID ? .on : .off
        }
        if engine.selectedCameraID != currentCameraSelection {
            currentCameraSelection = engine.selectedCameraID
            if let item = cameraMenu?.items.first(where: { repID($0.representedObject as? String ?? "") == engine.selectedCameraID }),
               !engine.selectedCameraID.isEmpty {
                currentCameraTitle = item.title
            } else {
                currentCameraTitle = "不使用摄像头"
            }
        }
        cameraMenu?.items.first?.title = currentCameraTitle
        for it in cameraMenu?.items ?? [] where it.action == #selector(camItemPicked(_:)) {
            it.state = repID(it.representedObject as? String ?? "") == engine.selectedCameraID ? .on : .off
        }
        for it in cameraMenu?.items ?? [] where it.title == "不使用摄像头" {
            it.state = engine.selectedCameraID.isEmpty ? .on : .off
        }
    }

    private func parse(_ s: String) -> SourceKind? {
        if s.hasPrefix("screen:") { return .screen(String(s.dropFirst("screen:".count))) }
        if s.hasPrefix("window:") { return .window(String(s.dropFirst("window:".count))) }
        if s.hasPrefix("muxed:") { return .muxed(String(s.dropFirst("muxed:".count))) }
        return nil
    }

    private func extractID(_ s: String) -> String {
        if let range = s.range(of: ":") { return String(s[range.upperBound...]) }
        return s
    }

    // MARK: - 录制状态同步

    func setRecording(_ isRecording: Bool) {
        timer?.invalidate()
        timer = nil
        recording = isRecording
        if !isRecording {
            elapsedSeconds = 0
            micLevel = 0
            paused = false
        }
        setMenusEnabled(!isRecording)
        if isRecording {
            recordStart = Date()
            let start = recordStart
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.elapsedSeconds = Int(Date().timeIntervalSince(start))
                self.needsDisplay = true
            }
        }
        needsDisplay = true
    }

    private func setMenusEnabled(_ enabled: Bool) {
        screenEnabled = enabled
        cameraEnabled = enabled
        audioEnabled = enabled
        // 布局保持可用：录制中允许同组内切换（条目级启用在 rebuildLayoutMenu 里）。
        outputEnabled = enabled
        audioMenu?.items.forEach { if $0.action != nil { $0.isEnabled = enabled } }
        cameraMenu?.items.forEach { if $0.action != nil { $0.isEnabled = enabled } }
    }

    // MARK: - 状态栏菜单复用入口（与底栏动作同一套逻辑）

    func statusPickScreen(_ rawId: String, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = rawId
        screenItemPicked(item)
    }

    func statusPickCamera(_ raw: String, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = raw
        camItemPicked(item)
    }

    func statusPickMic(_ raw: String, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = raw
        pickMic(item)
    }

    func statusToggleSystemAudio() {
        pickSystemAudio(NSMenuItem(title: "", action: nil, keyEquivalent: ""))
    }

    func statusToggleMirror() {
        toggleMirrorFromMenu(NSMenuItem(title: "", action: nil, keyEquivalent: ""))
    }

    func statusPickLayout(_ mode: LayoutMode) {
        engine?.layout = mode
        rebuildMenus()
    }

    func statusPickResolution(_ r: ResOption) {
        let item = NSMenuItem(title: r.menuName, action: nil, keyEquivalent: "")
        item.representedObject = r
        pickResolution(item)
    }

    func statusPickFrameRate(_ fps: Int) {
        let item = NSMenuItem(title: "\(fps) fps", action: nil, keyEquivalent: "")
        item.representedObject = fps
        pickFrameRate(item)
    }

    func statusToggleRecording() {
        toggleRecording()
    }

    // MARK: - 弱提醒气泡

    private let toast = ToastView()
    private var toastTimer: Timer?

    private func setupToastIfNeeded() {
        if toast.superview == nil { addSubview(toast) }
    }

    /// 气泡弱提醒：不抢焦点、不模态，2.6 秒自动消失。
    func showToast(_ text: String) {
        setupToastIfNeeded()
        toast.text = text
        toast.isHidden = false
        toast.alphaValue = 1
        toast.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            toast.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -90),
            toast.bottomAnchor.constraint(equalTo: topAnchor, constant: -6),
        ])
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: 2.6, repeats: false) { [weak self] _ in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                self.toast.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                self?.toast.isHidden = true
            })
        }
    }

    // MARK: - 录前可见 / 暂停 / 混音进度

    private func pauseToggled() {
        engine?.togglePause()
    }

    func setPaused(_ isPaused: Bool) {
        paused = isPaused
        needsDisplay = true
    }

    func setMicLevel(_ v: Float) {
        micLevel = v
        needsDisplay = true
    }

    func setMixProgress(_ p: Double?) {
        mixText = p.map { "正在整理音频… \(Int($0 * 100))%" }
        needsDisplay = true
    }
}

/// 自绘深色气泡：弱提醒文字，深色圆角底 + 白字。
@MainActor
final class ToastView: NSView {
    var text: String = "" {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var intrinsicContentSize: NSSize {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)]
        let size = (text as NSString).size(withAttributes: attrs)
        return NSSize(width: min(size.width + 28, 430), height: 30)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        NSColor(white: 0.15, alpha: 0.95).setFill()
        path.fill()
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white, .paragraphStyle: style]
        let ns = text as NSString
        let size = ns.size(withAttributes: attrs)
        ns.draw(in: NSRect(x: 10, y: bounds.midY - size.height / 2, width: bounds.width - 20, height: size.height), withAttributes: attrs)
    }
}