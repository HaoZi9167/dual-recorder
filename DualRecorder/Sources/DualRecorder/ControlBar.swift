import AppKit

/// 底部控制条：源选择、布局、输出设置、音频输入、录制按钮
@MainActor
final class ControlBar: NSView {
    weak var engine: Engine?

    private let screenPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let cameraPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let audioPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let layoutPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let outputPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let recordButton = RecordCapsuleButton(frame: NSRect(x: 0, y: 0, width: 118, height: 42))
    private let pauseButton = NSButton(frame: NSRect(x: 0, y: 0, width: 34, height: 30))
    private let micMeter = LevelMeterView(frame: NSRect(x: 0, y: 0, width: 6, height: 40))
    private let mixLabel = NSTextField(labelWithString: "")
    private var timer: Timer?
    private var recordStart = Date()
    /// 当前已选屏幕源的显示标题（pull-down 首项用于显示它）
    private var currentScreenTitle = "选择输入源…"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setup()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 8
        // 底对齐：带标签的组与无标签控件（复选框、图标按钮、计时器）底部基线一致，
        // 所有输入控件（下拉框/按钮/复选框）高度统一为 30pt。
        stack.alignment = .bottom
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 18, bottom: 10, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        func group(_ title: String, _ control: NSView) -> NSStackView {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.alignment = .left
            let s = NSStackView(views: [label, control])
            s.orientation = .vertical
            s.spacing = 3
            s.alignment = .leading
            // 标签行统一高度，让所有带标签的控件在同一水平线上
            label.heightAnchor.constraint(equalToConstant: 14).isActive = true
            return s
        }

        /// 统一的控件高度（下拉框、按钮、复选框一致）
        let controlHeight: CGFloat = 30
        func fixControlHeight(_ v: NSView, _ h: CGFloat = controlHeight) {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.heightAnchor.constraint(equalToConstant: h).isActive = true
        }

        screenPopup.translatesAutoresizingMaskIntoConstraints = false
        screenPopup.font = .systemFont(ofSize: 12)
        cameraPopup.translatesAutoresizingMaskIntoConstraints = false
        cameraPopup.font = .systemFont(ofSize: 12)
        audioPopup.translatesAutoresizingMaskIntoConstraints = false
        audioPopup.font = .systemFont(ofSize: 12)

        // 下拉框宽度：min 防止被挤成只剩箭头，max 防止最长菜单项把控制条撑爆；
        // 多余空间优先给屏幕下拉框（hugging 最低），其余控件保持固定优先宽度。
        func tunePopup(_ p: NSPopUpButton, min: CGFloat, max: CGFloat, hugging: NSLayoutConstraint.Priority = .defaultHigh) {
            p.setContentHuggingPriority(hugging, for: .horizontal)
            p.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            p.widthAnchor.constraint(greaterThanOrEqualToConstant: min).isActive = true
            p.widthAnchor.constraint(lessThanOrEqualToConstant: max).isActive = true
        }
        tunePopup(screenPopup, min: 170, max: 420, hugging: .defaultLow)
        tunePopup(cameraPopup, min: 120, max: 200)
        tunePopup(audioPopup, min: 178, max: 238)
        for p in [screenPopup, cameraPopup, audioPopup] { fixControlHeight(p) }

        stack.addArrangedSubview(group("输入源", screenPopup))
        stack.addArrangedSubview(group("摄像头", cameraPopup))
        // 电平表横条放在「音频输入」标签右侧同一行（不录制时隐藏）。
        let audioLabel = NSTextField(labelWithString: "音频输入")
        audioLabel.font = .systemFont(ofSize: 11)
        audioLabel.textColor = .secondaryLabelColor
        audioLabel.heightAnchor.constraint(equalToConstant: 14).isActive = true
        let audioHeader = NSStackView(views: [audioLabel, micMeter])
        audioHeader.orientation = .horizontal
        audioHeader.spacing = 6
        audioHeader.alignment = .centerY
        micMeter.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        let audioCol = NSStackView(views: [audioHeader, audioPopup])
        audioCol.orientation = .vertical
        audioCol.spacing = 3
        audioCol.alignment = .leading
        stack.addArrangedSubview(audioCol)

        layoutPopup.translatesAutoresizingMaskIntoConstraints = false
        tunePopup(layoutPopup, min: 146, max: 178)
        layoutPopup.target = self
        layoutPopup.action = #selector(layoutChanged(_:))
        rebuildLayoutMenu()
        stack.addArrangedSubview(group("布局", layoutPopup))

        outputPopup.translatesAutoresizingMaskIntoConstraints = false
        tunePopup(outputPopup, min: 160, max: 184)
        outputPopup.autoenablesItems = false
        if #available(macOS 15.0, *) { outputPopup.usesItemFromMenu = true }
        rebuildOutputMenu()
        stack.addArrangedSubview(group("输出设置", outputPopup))

        // 录前可见：摄像头缩略图 + 麦克风电平表 + 暂停按钮 + 混音进度
        micMeter.translatesAutoresizingMaskIntoConstraints = false
        micMeter.heightAnchor.constraint(equalToConstant: 5).isActive = true
        micMeter.setContentHuggingPriority(.init(100), for: .horizontal)
        micMeter.isHidden = true   // 不录制时不占位（否则是一根孤零零的竖杠）

        pauseButton.title = "⏸"
        pauseButton.bezelStyle = .rounded
        pauseButton.target = self
        pauseButton.action = #selector(pauseToggled)
        pauseButton.translatesAutoresizingMaskIntoConstraints = false
        pauseButton.widthAnchor.constraint(equalToConstant: 34).isActive = true
        pauseButton.heightAnchor.constraint(equalToConstant: 30).isActive = true
        pauseButton.isHidden = true

        mixLabel.translatesAutoresizingMaskIntoConstraints = false
        mixLabel.font = .systemFont(ofSize: 11)
        mixLabel.textColor = .secondaryLabelColor
        mixLabel.isHidden = true
        mixLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true

        stack.addArrangedSubview(pauseButton)
        stack.addArrangedSubview(mixLabel)


        recordButton.target = self
        recordButton.action = #selector(recordToggled(_:))
        recordButton.keyEquivalent = "\r"
        recordButton.translatesAutoresizingMaskIntoConstraints = false
        recordButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 145).isActive = true
        recordButton.heightAnchor.constraint(equalToConstant: 42).isActive = true
        // 录制按钮比普通控件高：放进 47pt 高的容器里，与「标签 14 + 间距 3 + 控件 30」整组等高居中
        let recordWrap = NSView()
        recordWrap.translatesAutoresizingMaskIntoConstraints = false
        recordWrap.addSubview(recordButton)
        NSLayoutConstraint.activate([
            recordWrap.heightAnchor.constraint(equalToConstant: 47),
            recordButton.centerYAnchor.constraint(equalTo: recordWrap.centerYAnchor),
            recordButton.leadingAnchor.constraint(equalTo: recordWrap.leadingAnchor),
            recordButton.trailingAnchor.constraint(equalTo: recordWrap.trailingAnchor),
            recordButton.topAnchor.constraint(greaterThanOrEqualTo: recordWrap.topAnchor),
            recordButton.bottomAnchor.constraint(lessThanOrEqualTo: recordWrap.bottomAnchor),
        ])
        let spacer = NSView(frame: .zero)
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        stack.addArrangedSubview(spacer)
        stack.addArrangedSubview(recordWrap)
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 12).isActive = true

        screenPopup.autoenablesItems = false
        audioPopup.target = self
        audioPopup.action = nil

        for popup in [screenPopup, cameraPopup, audioPopup, layoutPopup, outputPopup] {
            popup.controlSize = .small
            popup.heightAnchor.constraint(equalToConstant: 26).isActive = true
            popup.font = .systemFont(ofSize: 12)
        }
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        setupToast()
        rebuildMenus()
    }

    func rebuildMenus() {
        guard let engine else { return }
        let sources = engine.sources
        // 录制按钮始终可点：没源时点它给气泡弱提醒，而不是灰着不吭声。
        recordButton.isEnabled = true
        rebuildLayoutMenu()
        // 只替换变化的菜单，不清空下拉框标题或当前选项。
        let signature = SourceCatalog.snapshot(sources)
        if signature != frameSourceSignature || currentSourceSelection != engine.selectedSourceID {
            // 注意：这里不能抢先记 currentSourceSelection，
            // 否则末尾的 syncSelectionTitles 以为「没变化」而跳过标题/勾选同步。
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
        // 标题与勾选跟着引擎选择走：默认源程序化选中后底栏下拉也要显示名字。
        syncSelectionTitles()
    }

    private func rebuildScreenMenu() {
        guard let engine else { return }
        let sources = engine.sources
        let screenMenu = NSMenu(title: "屏幕 / 设备")
        screenMenu.autoenablesItems = false
        // 每轮扫描生成新的菜单，不在弹窗内就地清空重排。
        screenPopup.menu = screenMenu
        if #available(macOS 15.0, *) { screenPopup.usesItemFromMenu = true }
        screenPopup.addItem(withTitle: currentScreenTitle)
        screenPopup.item(at: 0)?.isEnabled = true
        func addScreenSection(_ title: String) {
            let item = NSMenuItem.sectionHeader(title: title)
            item.isEnabled = false
            if screenPopup.menu?.items.count ?? 0 > 0 { screenPopup.menu?.addItem(.separator()) }
            screenPopup.menu?.addItem(item)
        }
        func addScreenEntry(_ title: String, _ id: String) {
            let item = NSMenuItem(title: title, action: #selector(screenItemPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            screenPopup.menu?.addItem(item)
        }
        let deviceScreens = sources.deviceScreens
        let deviceWindows = sources.deviceWindows
        if sources.screens.isEmpty && sources.windows.isEmpty {
            let hint = NSMenuItem(title: "⚠️ 未检测到屏幕/窗口 — 请在「系统设置 → 隐私与安全性 → 屏幕录制」中授权本应用，将自动刷新", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            screenPopup.menu?.addItem(hint)
        }
        let muxed = sources.muxedDevices
        let showDeviceSection = !deviceScreens.isEmpty || !deviceWindows.isEmpty || !muxed.isEmpty
        if showDeviceSection {
            addScreenSection("连接的设备")
            for d in muxed {
                addScreenEntry(d.name, "muxed:\(d.id)")
            }
            for d in deviceScreens {
                addScreenEntry("\(d.name)  \(d.width)×\(d.height)", "screen:\(d.id)")
            }
            for w in deviceWindows {
                addScreenEntry(w.name, "window:\(w.id)")
            }
        }
        addScreenSection("显示器")
        for s in sources.screens where !deviceScreens.contains(where: { $0.id == s.id }) {
            addScreenEntry("\(s.name)  \(s.width)×\(s.height)", "screen:\(s.id)")
        }
        addScreenSection("窗口")
        for w in sources.windows where !deviceWindows.contains(where: { $0.id == w.id }) {
            addScreenEntry(w.name, "window:\(w.id)")
        }

        let camMenu = NSMenu(title: "摄像头")
        camMenu.autoenablesItems = false
        if #available(macOS 15.0, *) { cameraPopup.usesItemFromMenu = true }
        let titleItem = NSMenuItem(title: currentCameraTitle, action: nil, keyEquivalent: "")
        titleItem.isEnabled = true
        camMenu.addItem(titleItem)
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
        mirrorItem.isEnabled = cameraPopup.isEnabled
        camMenu.addItem(mirrorItem)
        let camListSig = camMenu.items.map(\.title).joined(separator: "\u{1F}") + engine.selectedCameraID + "\(currentMirrorState)"
        if camListSig != frameCameraSignature {
            frameCameraSignature = camListSig
            cameraPopup.menu = camMenu
        }
    }

    private var frameSourceSignature = ""
    private var currentMirrorState = true
    private var frameOutputSignature = ""
    private var frameAudioSignature = ""
    private var frameCameraSignature = ""
    private var currentCameraTitle = "不使用摄像头"
    private var currentCameraSelection = ""
    private var currentSourceSelection = ""

    private var currentAudioTitle = "不使用麦克风"
    private var currentMicSelection: String?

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
        outputPopup.menu = m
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
        audioPopup.menu = m
    }

    // MARK: - 动作

    @objc private func screenChanged(_ sender: NSPopUpButton) {
        guard let id = sender.selectedItem?.representedObject as? String else { return }
        currentSourceSelection = id
        if let item = sender.selectedItem {
            currentScreenTitle = item.title
            sender.item(at: 0)?.title = item.title
        }
        engine?.selectScreen(parse(id))
    }

    @objc private func screenItemPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        currentSourceSelection = id
        currentScreenTitle = sender.title
        screenPopup.item(at: 0)?.title = sender.title
        engine?.selectScreen(parse(id))
    }

    @objc private func camItemPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        currentCameraTitle = sender.title
        cameraPopup.item(at: 0)?.title = sender.title
        engine?.selectCamera(extractID(id))
        engine?.startCaptureSessionIfNeeded()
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
    }

    /// 底栏布局下拉：分组小标题 + 录制中组内可切。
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
        layoutPopup.menu = m
        if #available(macOS 15.0, *) { layoutPopup.usesItemFromMenu = true }
        if let idx = m.items.firstIndex(where: { ($0.representedObject as? LayoutMode) == engine.layout }) {
            layoutPopup.selectItem(at: idx)
        }
    }

    @objc private func layoutChanged(_ sender: NSPopUpButton) {
        guard let mode = sender.selectedItem?.representedObject as? LayoutMode else { return }
        engine?.layout = mode
    }

    /// 底栏下拉的菜单项直接带动作：不依赖 pop-up action 的单一派发路径。
    @objc private func layoutItemPicked(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? LayoutMode else { return }
        guard mode.section == engine?.layout.section || engine?.isRecording == false else { return }
        engine?.layout = mode
        if let idx = layoutPopup.menu?.items.firstIndex(of: sender) {
            layoutPopup.selectItem(at: idx)
        }
        rebuildMenus()
    }

    /// 菜单栏与底栏共用的编码切换入口。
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
            // 录制中保留当前采集会话，下次录制使用新设置。
            if let source = engine.capturer.currentSource { engine.selectScreen(source) }
        }
    }

    @objc private func pickSystemAudio(_ sender: NSMenuItem) {
        guard let engine else { return }
        engine.setSystemAudioEnabled(!engine.captureSystemAudio)
        rebuildAudioMenu()
        rebuildAudioMenu()
    }

    @objc private func toggleMirrorFromMenu(_ sender: NSMenuItem) {
        guard let engine else { return }
        currentMirrorState.toggle()
        engine.mirrorCamera = currentMirrorState
        frameCameraSignature = ""
        rebuildMenus()
    }


    @objc private func recordToggled(_ sender: NSButton) {
        toggleRecording()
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
        // 录前自检：没画面/硬盘不够直接用人话拦住，不产出空文件。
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

    /// representedObject 去掉类型前缀，得到裸 id（屏幕/窗口/复合/摄像头通用）。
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
            if let item = screenPopup.menu?.items.first(where: { repID($0.representedObject as? String ?? "") == engine.selectedSourceID }),
               !engine.selectedSourceID.isEmpty {
                currentScreenTitle = item.title
            } else {
                currentScreenTitle = "选择输入源…"
            }
            screenPopup.item(at: 0)?.title = currentScreenTitle
        }
        for it in screenPopup.menu?.items ?? [] where it.action == #selector(screenItemPicked(_:)) {
            it.state = repID(it.representedObject as? String ?? "") == engine.selectedSourceID ? .on : .off
        }
        if engine.selectedCameraID != currentCameraSelection {
            currentCameraSelection = engine.selectedCameraID
            if let item = cameraPopup.menu?.items.first(where: { repID($0.representedObject as? String ?? "") == engine.selectedCameraID }),
               !engine.selectedCameraID.isEmpty {
                currentCameraTitle = item.title
            } else {
                currentCameraTitle = "不使用摄像头"
            }
            cameraPopup.item(at: 0)?.title = currentCameraTitle
        }
        for it in cameraPopup.menu?.items ?? [] where it.action == #selector(camItemPicked(_:)) {
            it.state = repID(it.representedObject as? String ?? "") == engine.selectedCameraID ? .on : .off
        }
        for it in cameraPopup.menu?.items ?? [] where it.title == "不使用摄像头" {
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

    func setRecording(_ recording: Bool) {
        timer?.invalidate()
        timer = nil
        if !recording { recordButton.elapsedSeconds = 0 }
        recordButton.isRecordingState = recording
        pauseButton.isHidden = !recording
        micMeter.isHidden = !recording
        if !recording {
            micMeter.setLevel(0)
        }
        setMenusEnabled(!recording)
        if recording {
            recordStart = Date()
            let start = recordStart
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.recordButton.elapsedSeconds = Int(Date().timeIntervalSince(start))
            }
        } else {
        }
    }

    private func setMenusEnabled(_ enabled: Bool) {
        screenPopup.isEnabled = enabled
        cameraPopup.isEnabled = enabled
        audioPopup.isEnabled = enabled
        // 布局下拉保持可用：录制中允许同组内切换（条目级启用在 rebuildLayoutMenu 里）。
        layoutPopup.isEnabled = true
        outputPopup.isEnabled = enabled
        audioPopup.menu?.items.forEach { if $0.action != nil { $0.isEnabled = enabled } }
        cameraPopup.menu?.items.forEach { if $0.action != nil { $0.isEnabled = enabled } }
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
        if let idx = layoutPopup.itemArray.firstIndex(where: { ($0.representedObject as? LayoutMode) == mode }) {
            layoutPopup.selectItem(at: idx)
        }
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

    private let toast = NSView()
    private let toastLabel = NSTextField(labelWithString: "")
    private var toastTimer: Timer?

    private func setupToast() {
        toast.translatesAutoresizingMaskIntoConstraints = false
        toast.wantsLayer = true
        toast.layer?.cornerRadius = 8
        toast.layer?.backgroundColor = NSColor(white: 0.15, alpha: 0.95).cgColor
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastLabel.font = .systemFont(ofSize: 12)
        toastLabel.textColor = .white
        toastLabel.lineBreakMode = .byTruncatingTail
        toast.addSubview(toastLabel)
        addSubview(toast)
        NSLayoutConstraint.activate([
            toastLabel.leadingAnchor.constraint(equalTo: toast.leadingAnchor, constant: 12),
            toastLabel.trailingAnchor.constraint(equalTo: toast.trailingAnchor, constant: -12),
            toastLabel.topAnchor.constraint(equalTo: toast.topAnchor, constant: 7),
            toastLabel.bottomAnchor.constraint(equalTo: toast.bottomAnchor, constant: -7),
            toast.centerXAnchor.constraint(equalTo: recordButton.centerXAnchor),
            toast.bottomAnchor.constraint(equalTo: recordButton.topAnchor, constant: -10),
        ])
        toast.isHidden = true
    }

    /// 气泡弱提醒：不抢焦点、不模态，2.6 秒自动消失。
    func showToast(_ text: String) {
        toastLabel.stringValue = text
        toast.isHidden = false
        toast.alphaValue = 1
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

    @objc private func pauseToggled() {
        engine?.togglePause()
    }

    func setPaused(_ paused: Bool) {
        pauseButton.title = paused ? "▶" : "⏸"
    }

    func setMicLevel(_ v: Float) {
        micMeter.setLevel(v)
    }

    func setMixProgress(_ p: Double?) {
        if let p {
            mixLabel.stringValue = "正在整理音频… \(Int(p * 100))%"
            mixLabel.isHidden = false
        } else {
            mixLabel.isHidden = true
        }
    }
}

/// 细竖电平条：麦克风电平一眼可见，回答「刚才有没有录上」。
@MainActor
final class LevelMeterView: NSView {
    private var level: Float = 0

    func setLevel(_ v: Float) {
        level = min(max(v, 0), 1)
        needsDisplay = true
    }

    /// 横向左到右填充；超过 0.85 变橙色提示过响。
    override func draw(_ dirtyRect: NSRect) {
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 2.5, yRadius: 2.5).fill()
        guard level > 0.01 else { return }
        let w = bounds.width * CGFloat(level)
        (level > 0.85 ? NSColor.systemOrange : NSColor.systemGreen).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: w, height: bounds.height),
                     xRadius: 2.5, yRadius: 2.5).fill()
    }
}
