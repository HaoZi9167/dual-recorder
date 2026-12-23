import AppKit

/// 主菜单栏（左上角）的五个顶级菜单：输入源 / 摄像头 / 音频输入 / 布局 / 输出设置。
/// 每次打开菜单时按引擎当前状态重建：分组、✓ 当前选中、录制中禁用。
@MainActor
final class MainMenusController: NSObject, NSMenuDelegate {
    weak var engine: Engine?
    weak var controlBar: ControlBar?

    private let screenMenu = NSMenu(title: "输入源")
    private let cameraMenu = NSMenu(title: "摄像头")
    private let audioMenu = NSMenu(title: "音频输入")
    private let layoutMenu = NSMenu(title: "布局")
    private let outputMenu = NSMenu(title: "输出设置")

    override init() {
        super.init()
        for m in [screenMenu, cameraMenu, audioMenu, layoutMenu, outputMenu] {
            m.delegate = self
            m.autoenablesItems = false
        }
    }

    /// 把五个顶级菜单插进主菜单栏（应用菜单之后）。
    func install(in mainMenu: NSMenu) {
        for (m, title) in [(screenMenu, "输入源"), (cameraMenu, "摄像头"),
                           (audioMenu, "音频输入"), (layoutMenu, "布局"),
                           (outputMenu, "输出设置")] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = m
            mainMenu.addItem(item)
        }
    }

    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated { rebuild(menu) }
    }

    private func rebuild(_ menu: NSMenu) {
        guard let engine, controlBar != nil else { return }
        menu.removeAllItems()
        let recording = engine.isRecording
        let sources = engine.sources

        switch menu {
        case screenMenu:
            func section(_ title: String) {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                let header = NSMenuItem.sectionHeader(title: title)
                header.isEnabled = false
                menu.addItem(header)
            }
            func entry(_ title: String, _ rawId: String) {
                let it = NSMenuItem(title: title, action: #selector(pickScreen(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = rawId
                it.state = engine.selectedSourceID == bareID(rawId) ? .on : .off
                it.isEnabled = !recording
                menu.addItem(it)
            }
            let muxed = sources.muxedDevices
            let deviceScreens = sources.deviceScreens
            let deviceWindows = sources.deviceWindows
            if !deviceScreens.isEmpty || !deviceWindows.isEmpty || !muxed.isEmpty {
                section("连接的设备")
                for d in muxed { entry(d.name, "muxed:\(d.id)") }
                for d in deviceScreens { entry("\(d.name)  \(d.width)×\(d.height)", "screen:\(d.id)") }
                for w in deviceWindows { entry(w.name, "window:\(w.id)") }
            }
            section("显示器")
            for s in sources.screens where !deviceScreens.contains(where: { $0.id == s.id }) {
                entry("\(s.name)  \(s.width)×\(s.height)", "screen:\(s.id)")
            }
            section("窗口")
            for w in sources.windows where !deviceWindows.contains(where: { $0.id == w.id }) {
                entry(w.name, "window:\(w.id)")
            }
        case cameraMenu:
            for c in sources.cameras where !c.isDevice {
                addCamera(menu, c, raw: "camera:\(c.id)", recording: recording)
            }
            for c in sources.deviceCameras {
                addCamera(menu, c, raw: "camera:\(c.id)", recording: recording)
            }
            menu.addItem(.separator())
            let header = NSMenuItem.sectionHeader(title: "镜像摄像头")
            header.isEnabled = false
            menu.addItem(header)
            let mirror = NSMenuItem(title: "开启水平镜像", action: #selector(toggleMirror(_:)), keyEquivalent: "")
            mirror.target = self
            mirror.state = engine.mirrorCamera ? .on : .off
            mirror.isEnabled = !recording
            menu.addItem(mirror)
        case audioMenu:
            addSection(menu, "麦克风")
            let none = NSMenuItem(title: "不使用麦克风", action: #selector(pickMic(_:)), keyEquivalent: "")
            none.target = self
            none.representedObject = ""
            none.state = engine.micInputID == nil ? .on : .off
            none.isEnabled = !recording
            menu.addItem(none)
            for m in sources.mics {
                let it = NSMenuItem(title: m.name, action: #selector(pickMic(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = m.id
                it.state = engine.micInputID == m.id ? .on : .off
                it.isEnabled = !recording
                menu.addItem(it)
            }
            addSection(menu, "系统音频")
            let sys = NSMenuItem(title: "录制系统音频", action: #selector(toggleSystemAudio(_:)), keyEquivalent: "")
            sys.target = self
            sys.state = engine.captureSystemAudio ? .on : .off
            sys.isEnabled = !recording
            menu.addItem(sys)
        case layoutMenu:
            var lastSection: LayoutSection?
            for mode in LayoutMode.allCases {
                if mode.section != lastSection {
                    addSection(menu, mode.section == .pip ? "画中画" : "分屏")
                    lastSection = mode.section
                }
                let it = NSMenuItem(title: mode.menuName, action: #selector(pickLayout(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = mode
                it.state = engine.layout == mode ? .on : .off
                // 录制中：同一分组内两种布局可切，跨组锁死。
                it.isEnabled = !recording || mode.section == engine.layout.section
                menu.addItem(it)
            }
        case outputMenu:
            let saved = OutputSettingStore.current
            addSection(menu, "视频编码")
            for codec in VideoCodec.allCases {
                let it = NSMenuItem(title: codec.menuName, action: #selector(pickCodec(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = codec
                it.state = OutputSettingStore.codec == codec ? .on : .off
                it.isEnabled = !recording
                menu.addItem(it)
            }
            addSection(menu, "分辨率")
            for r in ResOption.allCases {
                let it = NSMenuItem(title: r.menuName, action: #selector(pickResolution(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = r
                it.state = saved.res == r ? .on : .off
                it.isEnabled = !recording
                menu.addItem(it)
            }
            addSection(menu, "帧率")
            for f in [30, 60] {
                let it = NSMenuItem(title: "\(f) fps", action: #selector(pickFrameRate(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = f
                it.state = saved.fps == f ? .on : .off
                it.isEnabled = !recording
                menu.addItem(it)
            }
            addSection(menu, "输出目录")
            let chooseDir = NSMenuItem(title: "选择输出目录…", action: #selector(chooseOutputDirectory(_:)), keyEquivalent: "")
            chooseDir.target = self
            menu.addItem(chooseDir)
            let openDir = NSMenuItem(title: "在访达中打开输出目录", action: #selector(revealOutputDirectory(_:)), keyEquivalent: "")
            openDir.target = self
            menu.addItem(openDir)
        default:
            break
        }
    }

    private func addCamera(_ menu: NSMenu, _ c: CameraSource, raw: String, recording: Bool) {
        let it = NSMenuItem(title: c.name, action: #selector(pickCamera(_:)), keyEquivalent: "")
        it.target = self
        it.representedObject = raw
        it.state = engine?.selectedCameraID == c.id ? .on : .off
        it.isEnabled = !recording
        menu.addItem(it)
    }

    /// 分组小标题（副标题），与底栏下拉的分组头样式一致。
    private func addSection(_ menu: NSMenu, _ title: String) {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let header = NSMenuItem.sectionHeader(title: title)
        header.isEnabled = false
        menu.addItem(header)
    }

    /// selectedSourceID 存裸 id，representedObject 带前缀：去前缀再比（与底栏一致）。
    private func bareID(_ s: String) -> String {
        for prefix in ["screen:", "window:", "muxed:", "camera:"] where s.hasPrefix(prefix) {
            return String(s.dropFirst(prefix.count))
        }
        return s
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
    @objc private func pickCodec(_ sender: NSMenuItem) {
        guard let codec = sender.representedObject as? VideoCodec else { return }
        controlBar?.statusPickCodec(codec)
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
}
