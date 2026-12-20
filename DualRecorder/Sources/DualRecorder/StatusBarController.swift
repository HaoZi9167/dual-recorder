import AppKit

/// 系统菜单栏状态项（NSStatusItem）：把底栏的选项组与录制/停止按钮镜像一份，
/// 不切换前台也能打开控制，实现全局控制。菜单每次打开时按引擎当前状态重建。
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    weak var controlBar: ControlBar?
    weak var engine: Engine?
    private var recording = false

    override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        updateButton()
    }

    func setRecording(_ recording: Bool) {
        self.recording = recording
        updateButton()
    }

    private func updateButton() {
        let symbol = recording ? "stop.circle.fill" : "record.circle"
        statusItem.button?.image = NSImage(systemSymbolName: symbol,
                                           accessibilityDescription: "Dual Recorder")
        statusItem.button?.contentTintColor = recording ? .systemRed : nil
        statusItem.button?.toolTip = recording ? "Dual Recorder — 正在录制" : "Dual Recorder — 双通道录屏"
    }

    // MARK: - 菜单构建（每次打开重建）

    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        // NSMenuDelegate 回调在主线程；类标记为 MainActor，这里直接切回。
        MainActor.assumeIsolated { rebuild() }
    }

    private func rebuild() {
        guard let engine, controlBar != nil else { return }
        menu.removeAllItems()
        let sources = engine.sources

        // ── 屏幕 / 设备 ──
        let screenItem = NSMenuItem(title: "屏幕 / 设备", action: nil, keyEquivalent: "")
        let screenMenu = NSMenu(title: "屏幕 / 设备")
        screenMenu.autoenablesItems = false
        func section(_ menu: NSMenu, _ title: String) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let header = NSMenuItem.sectionHeader(title: title)
            header.isEnabled = false
            menu.addItem(header)
        }
        func entry(_ menu: NSMenu, _ title: String, _ rawId: String) {
            let it = NSMenuItem(title: title, action: #selector(pickScreen(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = rawId
            it.state = engine.selectedSourceID == rawId ? .on : .off
            it.isEnabled = !recording
            menu.addItem(it)
        }
        let muxed = sources.muxedDevices
        let deviceScreens = sources.deviceScreens
        let deviceWindows = sources.deviceWindows
        if !deviceScreens.isEmpty || !deviceWindows.isEmpty || !muxed.isEmpty {
            section(screenMenu, "连接的设备")
            for d in muxed { entry(screenMenu, d.name, "muxed:\(d.id)") }
            for d in deviceScreens { entry(screenMenu, "\(d.name)  \(d.width)×\(d.height)", "screen:\(d.id)") }
            for w in deviceWindows { entry(screenMenu, w.name, "window:\(w.id)") }
        }
        section(screenMenu, "显示器")
        for s in sources.screens where !deviceScreens.contains(where: { $0.id == s.id }) {
            entry(screenMenu, "\(s.name)  \(s.width)×\(s.height)", "screen:\(s.id)")
        }
        section(screenMenu, "窗口")
        for w in sources.windows where !deviceWindows.contains(where: { $0.id == w.id }) {
            entry(screenMenu, w.name, "window:\(w.id)")
        }
        screenItem.submenu = screenMenu
        screenItem.isEnabled = false
        menu.addItem(screenItem)

        // ── 摄像头 ──
        let camItem = NSMenuItem(title: "摄像头", action: nil, keyEquivalent: "")
        let camMenu = NSMenu(title: "摄像头")
        camMenu.autoenablesItems = false
        for c in sources.cameras where !c.isDevice {
            addCamera(camMenu, c, raw: "camera:\(c.id)")
        }
        for c in sources.deviceCameras {
            addCamera(camMenu, c, raw: "camera:\(c.id)")
        }
        camMenu.addItem(.separator())
        let mirrorHeader = NSMenuItem.sectionHeader(title: "镜像摄像头")
        mirrorHeader.isEnabled = false
        camMenu.addItem(mirrorHeader)
        let mirror = NSMenuItem(title: "开启水平镜像", action: #selector(toggleMirror(_:)), keyEquivalent: "")
        mirror.target = self
        mirror.state = engine.mirrorCamera ? .on : .off
        mirror.isEnabled = !recording
        camMenu.addItem(mirror)
        camItem.submenu = camMenu
        camItem.isEnabled = false
        menu.addItem(camItem)

        // ── 音频输入 ──
        let audioItem = NSMenuItem(title: "音频输入", action: nil, keyEquivalent: "")
        let audioMenu = NSMenu(title: "音频输入")
        audioMenu.autoenablesItems = false
        let none = NSMenuItem(title: "不使用麦克风", action: #selector(pickMic(_:)), keyEquivalent: "")
        none.target = self
        none.representedObject = ""
        none.state = engine.micInputID == nil ? .on : .off
        none.isEnabled = !recording
        audioMenu.addItem(none)
        for m in sources.mics {
            let it = NSMenuItem(title: m.name, action: #selector(pickMic(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = m.id
            it.state = engine.micInputID == m.id ? .on : .off
            it.isEnabled = !recording
            audioMenu.addItem(it)
        }
        audioMenu.addItem(.separator())
        let sys = NSMenuItem(title: "录制系统音频", action: #selector(toggleSystemAudio(_:)), keyEquivalent: "")
        sys.target = self
        sys.state = engine.captureSystemAudio ? .on : .off
        sys.isEnabled = !recording
        audioMenu.addItem(sys)
        audioItem.submenu = audioMenu
        audioItem.isEnabled = false
        menu.addItem(audioItem)

        // ── 布局 ──
        let layoutItem = NSMenuItem(title: "布局", action: nil, keyEquivalent: "")
        let layoutMenu = NSMenu(title: "布局")
        layoutMenu.autoenablesItems = false
        for mode in LayoutMode.allCases {
            let it = NSMenuItem(title: mode.menuName, action: #selector(pickLayout(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = mode
            it.state = engine.layout == mode ? .on : .off
            it.isEnabled = !recording
            layoutMenu.addItem(it)
        }
        layoutItem.submenu = layoutMenu
        layoutItem.isEnabled = false
        menu.addItem(layoutItem)

        // ── 输出设置 ──
        let outItem = NSMenuItem(title: "输出设置", action: nil, keyEquivalent: "")
        let outMenu = NSMenu(title: "输出设置")
        outMenu.autoenablesItems = false
        let saved = OutputSettingStore.current
        for r in ResOption.allCases {
            let it = NSMenuItem(title: r.menuName, action: #selector(pickResolution(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = r
            it.state = saved.res == r ? .on : .off
            it.isEnabled = !recording
            outMenu.addItem(it)
        }
        for f in [30, 60] {
            let it = NSMenuItem(title: "\(f) fps", action: #selector(pickFrameRate(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = f
            it.state = saved.fps == f ? .on : .off
            it.isEnabled = !recording
            outMenu.addItem(it)
        }
        outMenu.addItem(.separator())
        let chooseDir = NSMenuItem(title: "选择输出目录…", action: #selector(chooseOutputDirectory(_:)), keyEquivalent: "")
        chooseDir.target = self
        outMenu.addItem(chooseDir)
        let openDir = NSMenuItem(title: "在访达中打开输出目录", action: #selector(revealOutputDirectory(_:)), keyEquivalent: "")
        openDir.target = self
        outMenu.addItem(openDir)
        outItem.submenu = outMenu
        outItem.isEnabled = false
        menu.addItem(outItem)

        // ── 录制 / 停止 ──
        menu.addItem(.separator())
        let record = NSMenuItem(title: recording ? "■ 停止录制" : "● 开始录制",
                                action: #selector(toggleRecord(_:)), keyEquivalent: "")
        record.target = self
        menu.addItem(record)

        // ── 窗口 ──
        menu.addItem(.separator())
        let show = NSMenuItem(title: "显示主窗口", action: #selector(showMainWindow(_:)), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
    }

    private func addCamera(_ menu: NSMenu, _ c: CameraSource, raw: String) {
        let it = NSMenuItem(title: c.name, action: #selector(pickCamera(_:)), keyEquivalent: "")
        it.target = self
        it.representedObject = raw
        it.state = engine?.selectedCameraID == c.id ? .on : .off
        it.isEnabled = !recording
        menu.addItem(it)
    }

    // MARK: - 动作（转发到底栏同一套逻辑）

    @objc private func pickScreen(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        controlBar?.statusPickScreen(raw, title: sender.title)
    }
    @objc private func pickCamera(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        controlBar?.statusPickCamera(raw, title: sender.title)
    }
    @objc private func pickMic(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        controlBar?.statusPickMic(raw, title: sender.title)
    }
    @objc private func toggleSystemAudio(_ sender: NSMenuItem) {
        controlBar?.statusToggleSystemAudio()
    }
    @objc private func toggleMirror(_ sender: NSMenuItem) {
        controlBar?.statusToggleMirror()
    }
    @objc private func pickLayout(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? LayoutMode else { return }
        controlBar?.statusPickLayout(mode)
    }
    @objc private func pickResolution(_ sender: NSMenuItem) {
        guard let r = sender.representedObject as? ResOption else { return }
        controlBar?.statusPickResolution(r)
    }
    @objc private func pickFrameRate(_ sender: NSMenuItem) {
        guard let f = sender.representedObject as? Int else { return }
        controlBar?.statusPickFrameRate(f)
    }
    @objc private func chooseOutputDirectory(_ sender: NSMenuItem) {
        (NSApp.delegate as? AppDelegate)?.mainWindowController?.openSettings()
    }
    @objc private func revealOutputDirectory(_ sender: NSMenuItem) {
        try? FileManager.default.createDirectory(at: ExportPath.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(ExportPath.directory)
    }
    @objc private func toggleRecord(_ sender: NSMenuItem) {
        controlBar?.statusToggleRecording()
    }
    @objc private func showMainWindow(_ sender: NSMenuItem) {
        NSApp.activate(ignoringOtherApps: true)
        (NSApp.delegate as? AppDelegate)?.mainWindowController?.showWindow(nil)
    }
}
