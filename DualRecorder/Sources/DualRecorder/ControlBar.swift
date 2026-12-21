import AppKit

/// 底部控制条：整条液态玻璃底板（NSGlassEffectView 作背景兄弟节点铺满底栏），
/// 视频画布延伸到底栏之下直至窗口底部，玻璃透出模糊视频。
///
/// 渲染实测（macOS 27 本窗口）：
/// - 无 layer 的原生控件像素完全不画；layer + 非白底才画内容（录制红胶囊实证）；
/// - NSGlassEffectView 的 contentView 内放原生控件会卡死主线程 → 玻璃只作背景；
/// - NSPopUpButton 在本窗口连内容带箭头都不画 → 字段改用原生 NSButton（点击弹原生 NSMenu）；
/// - 约束不能在 addSubview 之前激活（会卡死主线程）。
/// 列标题（输入源/摄像头/…）自绘小字置于选框上方（draw(at:) 点式绘制可靠）。
/// 鼠标静止 2 秒自动隐藏底栏（录制中不隐藏）；暂停按钮已按需求移除。
@MainActor
final class ControlBar: NSView {
    weak var engine: Engine?

    // 列标题与当前选项
    private var currentScreenTitle = "选择输入源…"
    private var currentCameraTitle = "不使用摄像头"
    private var currentAudioTitle = "不使用麦克风"
    private var currentSourceSelection = ""
    private var currentCameraSelection = ""
    private var currentMicSelection: String?
    private var currentMirrorState = true

    // 菜单（原生 NSMenu，点字段按钮弹出）
    private var screenMenu: NSMenu?
    private var cameraMenu: NSMenu?
    private var audioMenu: NSMenu?
    private var layoutMenu: NSMenu?
    private var outputMenu: NSMenu?

    // 原生控件引用
    private var screenBtn: NSButton!
    private var cameraBtn: NSButton!
    private var audioBtn: NSButton!
    private var layoutBtn: NSButton!
    private var outputBtn: NSButton!
    private var fieldBtns: [NSButton] = []
    private var micMeter: NSProgressIndicator!
    private var recordBtn: NSButton!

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

    // 自动隐藏
    private var hideTimer: Timer?

    static let fieldCaptions = ["输入源", "摄像头", "音频输入", "布局", "输出设置"]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        heightAnchor.constraint(equalToConstant: 63).isActive = true
        buildNativeUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 整条玻璃底板 + 原生控件组装。
    private func buildNativeUI() {
        let glass = Glass.wrapper(around: NSView(), cornerRadius: 0)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        func makeField(_ tag: Int, _ maxWidth: CGFloat) -> NSButton {
            let b = NSButton(frame: .zero)
            b.isBordered = false
            b.wantsLayer = true
            b.layer?.backgroundColor = NSColor(white: 0.97, alpha: 0.9).cgColor
            b.layer?.cornerRadius = 7
            b.tag = tag
            b.target = self
            b.action = #selector(fieldClicked(_:))
            b.translatesAutoresizingMaskIntoConstraints = false
            addSubview(b)
            b.heightAnchor.constraint(equalToConstant: 26).isActive = true
            b.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth).isActive = true
            return b
        }
        screenBtn = makeField(0, 420)
        cameraBtn = makeField(1, 200)
        audioBtn = makeField(2, 238)
        layoutBtn = makeField(3, 200)
        outputBtn = makeField(4, 180)
        fieldBtns = [screenBtn, cameraBtn, audioBtn, layoutBtn, outputBtn]
        for b in fieldBtns {
            b.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -2).isActive = true
        }
        screenBtn.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22).isActive = true
        cameraBtn.leadingAnchor.constraint(equalTo: screenBtn.trailingAnchor, constant: 8).isActive = true
        audioBtn.leadingAnchor.constraint(equalTo: cameraBtn.trailingAnchor, constant: 8).isActive = true
        layoutBtn.leadingAnchor.constraint(equalTo: audioBtn.trailingAnchor, constant: 8).isActive = true
        outputBtn.leadingAnchor.constraint(equalTo: layoutBtn.trailingAnchor, constant: 8).isActive = true

        // 麦克风电平：原生进度条（录制中可见）
        micMeter = NSProgressIndicator()
        micMeter.style = .bar
        micMeter.isIndeterminate = false
        micMeter.minValue = 0
        micMeter.maxValue = 1
        micMeter.wantsLayer = true
        micMeter.layer?.backgroundColor = NSColor(white: 0.97, alpha: 0.9).cgColor
        micMeter.translatesAutoresizingMaskIntoConstraints = false
        addSubview(micMeter)
        micMeter.widthAnchor.constraint(equalToConstant: 60).isActive = true
        micMeter.isHidden = true

        recordBtn = NSButton(frame: .zero)
        recordBtn.isBordered = false
        recordBtn.wantsLayer = true
        recordBtn.layer?.backgroundColor = NSColor(red: 0.93, green: 0.28, blue: 0.23, alpha: 1).cgColor
        recordBtn.layer?.cornerRadius = 21
        recordBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(recordBtn)
        recordBtn.widthAnchor.constraint(equalToConstant: 145).isActive = true
        recordBtn.heightAnchor.constraint(equalToConstant: 42).isActive = true
        recordBtn.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 2).isActive = true
        recordBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22).isActive = true
        recordBtn.target = self
        recordBtn.action = #selector(recordClicked)

        micMeter.centerYAnchor.constraint(equalTo: recordBtn.centerYAnchor).isActive = true
        micMeter.trailingAnchor.constraint(equalTo: recordBtn.leadingAnchor, constant: -8).isActive = true
        outputBtn.trailingAnchor.constraint(lessThanOrEqualTo: micMeter.leadingAnchor, constant: -8).isActive = true

        // 标题条放在最上层（玻璃是子视图会盖住自身 draw），且不拦鼠标。
        let captionStrip = CaptionStrip()
        captionStrip.bar = self
        captionStrip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(captionStrip)
        NSLayoutConstraint.activate([
            captionStrip.leadingAnchor.constraint(equalTo: leadingAnchor),
            captionStrip.trailingAnchor.constraint(equalTo: trailingAnchor),
            captionStrip.topAnchor.constraint(equalTo: topAnchor),
            captionStrip.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        syncFieldTitles()
        syncRecordTitle()
    }

    /// 下拉按钮显示标题 = 列标签 · 当前值（标签并入原生按钮，零自绘）。
    static func menuTitle(_ caption: String, _ value: String) -> String {
        value.isEmpty ? caption : caption + " · " + value
    }

    // MARK: - 字段点击弹原生菜单

    @objc private func fieldClicked(_ sender: NSButton) {
        let menus = [screenMenu, cameraMenu, audioMenu, layoutMenu, outputMenu]
        guard sender.tag >= 0, sender.tag < menus.count, let menu = menus[sender.tag] else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
    }

    private func syncFieldTitles() {
        let saved = OutputSetting(res: engine?.resOption ?? OutputSettingStore.current.res,
                                  fps: engine?.frameRate ?? OutputSettingStore.current.fps)
        let values = [currentScreenTitle, currentCameraTitle, currentAudioTitle,
                      engine?.layout.menuName ?? "选择布局…", saved.menuName]
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor(white: 0.15, alpha: 1),
        ]
        for (b, v) in zip(fieldBtns, values) {
            b.attributedTitle = NSAttributedString(string: v + "  ▾", attributes: attrs)
        }
        needsDisplay = true
    }

    @objc private func recordClicked() {
        toggleRecording()
    }

    private func syncRecordTitle() {
        let label: String
        if let mixText {
            label = mixText
        } else if recording {
            label = String(format: "●  %d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
        } else {
            label = "●  录制"
        }
        recordBtn.attributedTitle = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white,
        ])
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
        screenBtn.menu = screenMenu
        cameraBtn.menu = cameraMenu
        audioBtn.menu = audioMenu
        layoutBtn.menu = layoutMenu
        outputBtn.menu = outputMenu
        syncFieldTitles()
    }

    private func rebuildScreenMenu() {
        guard let engine else { return }
        let sources = engine.sources
        let screenMenu = NSMenu(title: "屏幕 / 设备")
        screenMenu.autoenablesItems = false
        let titleItem = NSMenuItem(title: Self.menuTitle("输入源", currentScreenTitle), action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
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
        let camTitleItem = NSMenuItem(title: Self.menuTitle("摄像头", currentCameraTitle), action: nil, keyEquivalent: "")
        camTitleItem.isEnabled = false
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
        let title = NSMenuItem(title: Self.menuTitle("输出设置", saved.menuName), action: nil, keyEquivalent: "")
        title.isEnabled = false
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
        let title = NSMenuItem(title: Self.menuTitle("音频输入", currentAudioTitle), action: nil, keyEquivalent: "")
        title.isEnabled = false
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
        let titleItem = NSMenuItem(title: Self.menuTitle("布局", engine.layout.menuName), action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        m.addItem(titleItem)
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
        engine?.selectScreen(parse(id))
        syncFieldTitles()
        needsDisplay = true
    }

    @objc private func camItemPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        currentCameraTitle = sender.title
        engine?.selectCamera(extractID(id))
        engine?.startCaptureSessionIfNeeded()
        syncFieldTitles()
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
        screenMenu?.items.first?.title = Self.menuTitle("输入源", currentScreenTitle)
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
        cameraMenu?.items.first?.title = Self.menuTitle("摄像头", currentCameraTitle)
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
        micMeter?.isHidden = !isRecording
        if !isRecording {
            elapsedSeconds = 0
            micLevel = 0
            paused = false
        }
        setMenusEnabled(!isRecording)
        syncRecordTitle()
        if isRecording {
            recordStart = Date()
            let start = recordStart
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.elapsedSeconds = Int(Date().timeIntervalSince(start))
                self.syncRecordTitle()
            }
        }
    }

    private func setMenusEnabled(_ enabled: Bool) {
        screenEnabled = enabled
        cameraEnabled = enabled
        audioEnabled = enabled
        // 布局保持可用：录制中允许同组内切换（条目级启用在 rebuildLayoutMenu 里）。
        outputEnabled = enabled
        for b in fieldBtns {
            // 布局与摄像头录制中也可改（同组布局、摄像头即换即合）；其余录制中禁用。
            b.isEnabled = b === screenBtn ? screenEnabled
                : b === audioBtn ? audioEnabled
                : b === outputBtn ? outputEnabled : true
        }
        audioMenu?.items.forEach { if $0.action != nil { $0.isEnabled = enabled } }
    }

    /// 标题条自绘用的选框 frame（ControlBar 坐标系）。
    func fieldCaptionFrames() -> [NSRect] { fieldBtns.map(\.frame) }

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

    // MARK: - 鼠标静止自动隐藏（录制中不隐藏）

    func userActivity() {
        hideTimer?.invalidate()
        if isHidden || alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                self.animator().alphaValue = 1
            } completionHandler: { [weak self] in
                self?.isHidden = false
            }
            isHidden = false
        }
        guard !recording else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            guard let self, !self.recording else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.3
                self.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self else { return }
                if !self.recording { self.isHidden = true }
            })
        }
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

    // MARK: - 录制中可见 / 电平 / 混音进度

    func setPaused(_ isPaused: Bool) {
        paused = isPaused
    }

    func setMicLevel(_ v: Float) {
        micLevel = v
        micMeter?.doubleValue = Double(max(0, min(1, v)))
    }

    func setMixProgress(_ p: Double?) {
        mixText = p.map { "整理音频… \(Int($0 * 100))%" }
        syncRecordTitle()
    }
}

/// 标题条：在选框上方自绘列小标题。玻璃是兄弟子视图会盖住 ControlBar 自身的
/// draw()，故标题单独放一个最上层子视图；不拦截鼠标。
@MainActor
final class CaptionStrip: NSView {
    weak var bar: ControlBar?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let frames = bar?.fieldCaptionFrames() else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor(white: 0.95, alpha: 0.95),
        ]
        for (i, r) in frames.enumerated() where r.maxY > 0 {
            let s = ControlBar.fieldCaptions[i] as NSString
            s.draw(at: NSPoint(x: r.minX, y: r.maxY + 5), withAttributes: attrs)
        }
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
