import AppKit

/// 底部控制条：macOS 27 毛玻璃底板（NSVisualEffectView vibrancy 材质）+
/// 系统原生 NSPopUpButton 选项框 + 液态玻璃录制胶囊（NSGlassEffectView）。
///
/// 渲染实测（macOS 27 本窗口）：
/// - NSGlassEffectView 的 contentView 内放原生控件会卡死主线程 → 玻璃只作胶囊背景，
///   胶囊标题用自绘文字；
/// - NSPopUpButton 作毛玻璃底板的兄弟节点（不放进任何容器 contentView）原生渲染正常；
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
    private var screenPop: NSPopUpButton!
    private var cameraPop: NSPopUpButton!
    private var audioPop: NSPopUpButton!
    private var layoutPop: NSPopUpButton!
    private var outputPop: NSPopUpButton!
    private var fieldPops: [NSPopUpButton] = []
    private var recordCapsule: NSButton!
    private var capsuleWC: NSLayoutConstraint!
    private var pauseBtn: NSButton!
    // 自建的五个菜单（setup 阶段 pop.menu 是弹窗按钮自带默认菜单，未初始化时
    // item(at:) 会抛 NSInternalInconsistencyException，同步只认这里登记的菜单）。
    private var popMenus: [NSMenu?] = [nil, nil, nil, nil, nil]
    // 隐藏占位项标记：标题不在菜单里时插一条 isHidden 项仅供选框显示标题，
    // 下拉列表不显示它（否则菜单首行会出现重复的当前选中项）。
    private static let placeholderTag = -999

    // 录制态
    private var recording = false
    private var paused = false
    private var elapsedSeconds = 0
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
        heightAnchor.constraint(equalToConstant: 76).isActive = true
        buildNativeUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 整条玻璃底板 + 原生控件组装。
    private func buildNativeUI() {
        // 底板：毛玻璃（NSVisualEffectView vibrancy）——液态玻璃透明度太高、
        // 桌面内容透过来可读性差，实测后改回毛玻璃。原生控件作兄弟节点覆盖其上。
        let vev = NSVisualEffectView()
        vev.material = .popover
        vev.blendingMode = .withinWindow
        vev.state = .active
        let frost: NSView = vev
        frost.wantsLayer = true
        frost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(frost)
        NSLayoutConstraint.activate([
            frost.leadingAnchor.constraint(equalTo: leadingAnchor),
            frost.trailingAnchor.constraint(equalTo: trailingAnchor),
            frost.topAnchor.constraint(equalTo: topAnchor),
            frost.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        func makeField(_ tag: Int, _ minW: CGFloat, _ maxW: CGFloat,
                       hugging: NSLayoutConstraint.Priority = .defaultHigh) -> NSPopUpButton {
            let p = NSPopUpButton(frame: .zero, pullsDown: false)
            p.font = .systemFont(ofSize: 12)
            p.controlSize = .small
            p.tag = tag
            p.translatesAutoresizingMaskIntoConstraints = false
            // min 防挤、max 防撑爆；hugging 决定多余空间归谁（屏幕框拉伸，其余固定）。
            p.setContentHuggingPriority(hugging, for: .horizontal)
            p.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(p)
            p.heightAnchor.constraint(equalToConstant: 30).isActive = true
            p.widthAnchor.constraint(greaterThanOrEqualToConstant: minW).isActive = true
            p.widthAnchor.constraint(lessThanOrEqualToConstant: maxW).isActive = true
            return p
        }
        screenPop = makeField(0, 170, 420, hugging: .defaultLow)
        cameraPop = makeField(1, 120, 200)
        audioPop = makeField(2, 178, 238)
        layoutPop = makeField(3, 146, 200)
        outputPop = makeField(4, 160, 184)
        fieldPops = [screenPop, cameraPop, audioPop, layoutPop, outputPop]
        for p in fieldPops {
            p.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 6).isActive = true
        }
        screenPop.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22).isActive = true
        cameraPop.leadingAnchor.constraint(equalTo: screenPop.trailingAnchor, constant: 8).isActive = true
        audioPop.leadingAnchor.constraint(equalTo: cameraPop.trailingAnchor, constant: 8).isActive = true
        layoutPop.leadingAnchor.constraint(equalTo: audioPop.trailingAnchor, constant: 8).isActive = true
        outputPop.leadingAnchor.constraint(equalTo: layoutPop.trailingAnchor, constant: 8).isActive = true

        // 录制胶囊：完全原生 NSButton —— macOS 26 对标准控件自动施加玻璃质感，
        // 按下的膨胀/高光与 mouseUp 触发全部来自原生跟踪，不再自绘容器。
        let capsule = NSButton(title: "●  录制", target: self, action: #selector(recordButtonClicked))
        if #available(macOS 26.0, *) {
            // 原生液态玻璃胶囊按钮：玻璃 bezel + capsule 轮廓（macOS 26 新增素材）。
            capsule.bezelStyle = .glass
            capsule.borderShape = .capsule
        } else {
            capsule.bezelStyle = .rounded
        }
        capsule.isBordered = true
        capsule.bezelColor = NSColor(red: 0.93, green: 0.28, blue: 0.23, alpha: 1)
        capsule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(capsule)
        recordCapsule = capsule
        capsuleWC = capsule.widthAnchor.constraint(equalToConstant: 150)
        NSLayoutConstraint.activate([
            capsuleWC,
            capsule.heightAnchor.constraint(equalToConstant: 44),
            capsule.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 2),
            capsule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
        ])
        syncRecordTitle()

        // 录制态圆形暂停按钮：液态玻璃圆形，圆心 = 原胶囊左端圆角圆心（trailing-150），
        // 半径 = 胶囊圆角半径 22；停止胶囊右端固定、向左缩短 22。
        let pause = NSButton()
        if #available(macOS 26.0, *) {
            pause.bezelStyle = .glass
            pause.borderShape = .circle
        } else {
            pause.bezelStyle = .rounded
        }
        pause.bezelColor = .white
        pause.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "暂停")
        pause.imagePosition = .imageOnly
        pause.contentTintColor = .black
        pause.target = self
        pause.action = #selector(pauseButtonClicked)
        pause.translatesAutoresizingMaskIntoConstraints = false
        pause.alphaValue = 0
        pause.isEnabled = false
        addSubview(pause)
        pauseBtn = pause
        NSLayoutConstraint.activate([
            pause.widthAnchor.constraint(equalToConstant: 44),
            pause.heightAnchor.constraint(equalToConstant: 44),
            pause.centerYAnchor.constraint(equalTo: capsule.centerYAnchor),
            pause.centerXAnchor.constraint(equalTo: capsule.trailingAnchor, constant: -150),
        ])

        outputPop.trailingAnchor.constraint(lessThanOrEqualTo: recordCapsule.leadingAnchor, constant: -8).isActive = true

        // 列标题：每条用约束对齐到对应选框（leading 对齐、底边贴选框顶），不手算坐标。
        for (i, p) in fieldPops.enumerated() {
            let lab = CaptionLabel(text: Self.fieldCaptions[i])
            lab.translatesAutoresizingMaskIntoConstraints = false
            addSubview(lab)
            NSLayoutConstraint.activate([
                lab.leadingAnchor.constraint(equalTo: p.leadingAnchor),
                lab.bottomAnchor.constraint(equalTo: p.topAnchor, constant: -3),
                lab.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            ])
        }
        syncFieldTitles()
        syncRecordTitle()
    }

    private func syncFieldTitles() {
        let saved = OutputSetting(res: engine?.resOption ?? OutputSettingStore.current.res,
                                  fps: engine?.frameRate ?? OutputSettingStore.current.fps)
        let values = [currentScreenTitle, currentCameraTitle, currentAudioTitle,
                      engine?.layout.menuName ?? "选择布局…", saved.menuName]
        for (i, pop) in fieldPops.enumerated() {
            let value = values[i]
            guard let menu = i < popMenus.count ? popMenus[i] : nil else { continue }
            for it in menu.items where it.tag == Self.placeholderTag {
                menu.removeItem(it)
            }
            let idx = menu.indexOfItem(withTitle: value)
            if idx >= 0, !menu.item(at: idx)!.isHidden {
                pop.selectItem(at: idx)
            } else {
                let placeholder = NSMenuItem(title: value, action: nil, keyEquivalent: "")
                placeholder.tag = Self.placeholderTag
                placeholder.isHidden = true
                menu.insertItem(placeholder, at: 0)
                pop.selectItem(at: 0)
            }
        }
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
        recordCapsule.attributedTitle = NSAttributedString(string: label, attributes: [
            .foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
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
        screenPop.menu = screenMenu
        cameraPop.menu = cameraMenu
        audioPop.menu = audioMenu
        layoutPop.menu = layoutMenu
        outputPop.menu = outputMenu
        popMenus = [screenMenu, cameraMenu, audioMenu, layoutMenu, outputMenu]
        for m in [screenMenu, cameraMenu, audioMenu, layoutMenu, outputMenu] {
            m?.autoenablesItems = false
        }
        syncFieldTitles()
    }

    private func rebuildScreenMenu() {
        guard let engine else { return }
        let sources = engine.sources
        let screenMenu = NSMenu(title: "屏幕 / 设备")
        screenMenu.autoenablesItems = false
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
        guard !recording else { showToast("录制中不能更改该设置，请先停止录制"); return }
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
        guard !recording else { showToast("录制中不能更改该设置，请先停止录制"); return }
        guard let id = sender.representedObject as? String else { return }
        currentSourceSelection = id
        currentScreenTitle = sender.title
        engine?.selectScreen(parse(id))
        rebuildMenus()
        needsDisplay = true
    }

    @objc private func camItemPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        currentCameraTitle = sender.title
        engine?.selectCamera(extractID(id))
        engine?.startCaptureSessionIfNeeded()
        rebuildMenus()
        needsDisplay = true
    }

    @objc private func pickMic(_ sender: NSMenuItem) {
        guard !recording else { showToast("录制中不能更改该设置，请先停止录制"); return }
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
        guard !recording else { showToast("录制中不能更改该设置，请先停止录制"); return }
        guard let codec = sender.representedObject as? VideoCodec else { return }
        OutputSettingStore.codec = codec
        rebuildMenus()
    }

    @objc private func pickResolution(_ sender: NSMenuItem) {
        guard !recording else { showToast("录制中不能更改该设置，请先停止录制"); return }
        guard let r = sender.representedObject as? ResOption else { return }
        applyOutputSetting(OutputSetting(res: r, fps: OutputSettingStore.current.fps), engine: engine)
    }

    @objc private func pickFrameRate(_ sender: NSMenuItem) {
        guard !recording else { showToast("录制中不能更改该设置，请先停止录制"); return }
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
        guard !recording else { showToast("录制中不能更改该设置，请先停止录制"); return }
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
    @objc func recordButtonClicked() {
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
        for it in cameraMenu?.items ?? [] where it.action == #selector(camItemPicked(_:)) {
            it.state = repID(it.representedObject as? String ?? "") == engine.selectedCameraID ? .on : .off
        }
        for it in cameraMenu?.items ?? [] where it.title == "不使用摄像头" {
            it.state = engine.selectedCameraID.isEmpty ? .on : .off
        }
        applyRecordingDimming()
    }

    /// 录制中锁定字段的菜单：仅当前选项保持亮色，其余灰显（仍可查看，点击时提示）。
    private func applyRecordingDimming() {
        for menu in [screenMenu, audioMenu, outputMenu] {
            for it in menu?.items ?? [] where it.action != nil {
                if recording && it.state != .on {
                    it.attributedTitle = NSAttributedString(string: it.title, attributes: [
                        .foregroundColor: NSColor(white: 0.55, alpha: 1),
                    ])
                } else {
                    it.attributedTitle = nil
                }
            }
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
            paused = false
        }
        NSAnimationContext.runAnimationGroup { [weak self] ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self?.capsuleWC.animator().constant = isRecording ? 128 : 150
            self?.pauseBtn.alphaValue = isRecording ? 1 : 0
        }
        pauseBtn.isEnabled = isRecording
        if !isRecording {
            pauseBtn.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "暂停")
        }
        rebuildMenus()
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
        pauseBtn.image = NSImage(systemSymbolName: isPaused ? "play.fill" : "pause.fill",
                                 accessibilityDescription: nil)
    }

    @objc private func pauseButtonClicked() {
        engine?.togglePause()
    }

    func setMicLevel(_ v: Float) {
        // 电平表已按用户要求移除；保留入口给音频回调。
    }

    func setMixProgress(_ p: Double?) {
        mixText = p.map { "整理音频… \(Int($0 * 100))%" }
        syncRecordTitle()
    }
}

/// 列小标题：自绘单行小字；位置由外部约束对齐到对应选框，不拦鼠标。
@MainActor
final class CaptionLabel: NSView {
    let text: String

    init(text: String) {
        self.text = text
        super.init(frame: .zero)
        heightAnchor.constraint(equalToConstant: 15).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        (text as NSString).draw(at: NSPoint(x: 0, y: (bounds.height - 13) / 2), withAttributes: attrs)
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

/// 录制胶囊容器：承载液态玻璃胶囊与自绘标题，整体可点击。
@MainActor
final class RecordCapsuleView: NSView {
    var onClick: (() -> Void)?

    private var pressing = false

    // 玻璃与标题是纯展示子视图：命中全部收归容器本身，否则子视图会吃掉点击。
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    // 原生玻璃按钮手感：按下时膨胀（轻微放大）做按压反馈，
    // 松开回弹后才触发动作——原生控件也是 mouseUp 触发，不是 mouseDown。
    /// 按压反馈回调（true=按下，false=松开），由 ControlBar 接线做膨胀与高光。
    var pressAnimator: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        pressing = true
        pressAnimator?(true)
    }

    override func mouseUp(with event: NSEvent) {
        guard pressing else { return }
        pressing = false
        pressAnimator?(false)
        // 在容器内松开才算一次点击（拖出去松开取消）。
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }
}

/// 胶囊自绘标题（居中）：玻璃 contentView 内不放原生控件，文字走自绘。
@MainActor
final class CapsuleTitleView: NSView {
    init() {
        super.init(frame: .zero)
    }

    var text: String = "" {
        didSet { needsDisplay = true }
    }
    var textColor: NSColor = .labelColor {
        didSet { needsDisplay = true }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: textColor,
            .paragraphStyle: style,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                                            y: (bounds.height - size.height) / 2),
                                withAttributes: attrs)
    }
}
