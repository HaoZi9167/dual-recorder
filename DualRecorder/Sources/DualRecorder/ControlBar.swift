import AppKit
import SwiftUI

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
final class ControlBar: NSView, NSMenuDelegate {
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
    private var recordHost: NSHostingView<RecordControl>!
    private var recordModel: RecordControlModel!
    // 自建的五个菜单（setup 阶段 pop.menu 是弹窗按钮自带默认菜单，未初始化时
    // item(at:) 会抛 NSInternalInconsistencyException，同步只认这里登记的菜单）。
    // 隐藏占位项标记：标题不在菜单里时插一条 isHidden 项仅供选框显示标题，
    // 下拉列表不显示它（否则菜单首行会出现重复的当前选中项）。
    private static let placeholderTag = -999

    // 录制态
    private var recording = false
    private var paused = false
    private var pausedOffset: TimeInterval = 0
    private var pauseStart: Date?
    private var elapsedSeconds = 0
    private var mixText: String?
    private var timer: Timer?
    private var recordStart = Date()

    // 签名去抖
    /// 当前处于打开跟踪中的菜单（menuNeedsUpdate/menuDidClose 维护）：
    /// 打开期间不重建，打开瞬间整体重建，杜绝重复/残留条目。
    private var openMenus = Set<NSMenu>()

    /// 是否有下拉菜单正处于打开跟踪中：每秒扫描据此让路，避免菜单打开卡顿。
    var anyMenuOpen: Bool { !openMenus.isEmpty }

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
                       hugging: NSLayoutConstraint.Priority = .defaultHigh,
                       pullsDown: Bool = false) -> NSPopUpButton {
            let p = NSPopUpButton(frame: .zero, pullsDown: pullsDown)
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
        // 全部用 pullsDown 样式：按钮标题固定取自菜单首项（隐藏标题项），
        // 点任何条目（含动作项）都不会改写按钮标题；勾选按 id 手动维护。
        screenPop = makeField(0, 170, 420, hugging: .defaultLow, pullsDown: true)
        cameraPop = makeField(1, 120, 200, pullsDown: true)
        audioPop = makeField(2, 178, 238, pullsDown: true)
        layoutPop = makeField(3, 146, 200, pullsDown: true)
        outputPop = makeField(4, 160, 184, pullsDown: true)
        fieldPops = [screenPop, cameraPop, audioPop, layoutPop, outputPop]
        for p in fieldPops {
            p.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 6).isActive = true
        }
        screenPop.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22).isActive = true
        cameraPop.leadingAnchor.constraint(equalTo: screenPop.trailingAnchor, constant: 8).isActive = true
        audioPop.leadingAnchor.constraint(equalTo: cameraPop.trailingAnchor, constant: 8).isActive = true
        layoutPop.leadingAnchor.constraint(equalTo: audioPop.trailingAnchor, constant: 8).isActive = true
        outputPop.leadingAnchor.constraint(equalTo: layoutPop.trailingAnchor, constant: 8).isActive = true

        // 录制控件改 SwiftUI：真 .glassEffectID 形变（停止时圆钮融回胶囊）。
        let model = RecordControlModel()
        model.onTap = { [weak self] in self?.recordButtonClicked() }
        model.onPauseTap = { [weak self] in self?.engine?.togglePause() }
        let host = NSHostingView(rootView: RecordControl(model: model))
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        recordHost = host
        recordModel = model
        NSLayoutConstraint.activate([
            host.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            host.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 2),
            host.widthAnchor.constraint(equalToConstant: 172),
            host.heightAnchor.constraint(equalToConstant: 44),
        ])

        outputPop.trailingAnchor.constraint(lessThanOrEqualTo: recordHost.leadingAnchor, constant: -8).isActive = true

        // 列标题：每条用约束对齐到对应选框（leading 对齐、底边贴选框顶），不手算坐标。
        for (i, p) in fieldPops.enumerated() {
            let lab = Self.makeCaption(Self.fieldCaptions[i])
            lab.translatesAutoresizingMaskIntoConstraints = false
            addSubview(lab)
            NSLayoutConstraint.activate([
                lab.leadingAnchor.constraint(equalTo: p.leadingAnchor),
                lab.bottomAnchor.constraint(equalTo: p.topAnchor, constant: -3),
                lab.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            ])
        }
        screenMenu = NSMenu(title: "屏幕 / 设备")
        cameraMenu = NSMenu(title: "摄像头")
        audioMenu = NSMenu(title: "音频输入")
        layoutMenu = NSMenu()
        outputMenu = NSMenu(title: "输出设置")
        for menu in [screenMenu, cameraMenu, audioMenu, layoutMenu, outputMenu] {
            menu?.autoenablesItems = false
            menu?.delegate = self
        }
        // 菜单挂到对应选框按钮上（pullsDown 首项即按钮标题）。
        if fieldPops.count >= 5 {
            screenPop.menu = screenMenu
            cameraPop.menu = cameraMenu
            audioPop.menu = audioMenu
            layoutPop.menu = layoutMenu
            outputPop.menu = outputMenu
        }
        syncFieldTitles()
        syncRecordTitle()
    }

    private func syncFieldTitles() {
        let saved = OutputSetting(res: engine?.resOption ?? OutputSettingStore.current.res,
                                  fps: engine?.frameRate ?? OutputSettingStore.current.fps)
        let values = [currentScreenTitle, currentCameraTitle, currentAudioTitle,
                      engine?.layout.menuName ?? "选择布局…", saved.menuName]
        // 标题统一写在每个菜单的首项（pullsDown 隐藏标题项）上；按钮标题再兜底刷一次。
        for (i, menu) in [screenMenu, cameraMenu, audioMenu, layoutMenu, outputMenu].enumerated() {
            guard let menu, let first = menu.items.first else { continue }
            if first.title != values[i] { first.title = values[i] }
            fieldPops[i].setTitle(values[i])
        }
        // 系统音频开启时，音频标题开头加一个 SF Symbol 扬声器。
        if let first = audioMenu?.items.first {
            if engine?.captureSystemAudio == true {
                first.attributedTitle = Self.speakerPrefixed(values[2])
            } else {
                first.attributedTitle = nil
            }
        }
    }

    /// SF Symbol 扬声器 + 空格 + 文字：作为菜单标题项的 attributedTitle。
    private static func speakerPrefixed(_ text: String) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        if let img = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil) {
            let att = NSTextAttachment()
            att.image = img
            att.bounds = CGRect(x: 0, y: -3, width: 13, height: 13)
            result.append(NSAttributedString(attachment: att))
            result.append(NSAttributedString(string: " "))
        }
        result.append(NSAttributedString(string: text))
        return result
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
        recordModel.elapsedText = label
    }

    // MARK: - 菜单构建

    func rebuildMenus() {
        guard let engine else { return }
        syncSelectionTitles()
        // 统一按「输出设置」方案：未打开的菜单整体重建（含首项隐藏标题项、分组与勾选）；
        // 打开中的菜单不动，打开瞬间由 menuNeedsUpdate 再整体重建一遍。
        if let m = screenMenu, !openMenus.contains(m) { populateScreenMenu(m) }
        if let m = cameraMenu, !openMenus.contains(m) { populateCameraMenu(m) }
        if let m = audioMenu, !openMenus.contains(m) { populateAudioMenu(m) }
        if let m = layoutMenu, !openMenus.contains(m) { populateLayoutMenu(m) }
        if let m = outputMenu, !openMenus.contains(m) { populateOutputMenu(m) }
        syncFieldTitles()
    }

    /// pullsDown 首项（隐藏标题项）：决定按钮标题、不出现在菜单列表里。
    private func addTitleItem(_ m: NSMenu, _ title: String) {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = true
        m.addItem(it)
    }

    private static func makeCaption(_ text: String) -> NSTextField {
        let lab = NSTextField(labelWithString: text)
        lab.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        lab.textColor = .secondaryLabelColor
        lab.heightAnchor.constraint(equalToConstant: 15).isActive = true
        return lab
    }

    private func populateScreenMenu(_ m: NSMenu) {
        guard let engine else { return }
        let sources = engine.sources
        m.removeAllItems()
        addTitleItem(m, currentScreenTitle)
        func addSection(_ title: String) {
            if m.items.count > 1 { m.addItem(.separator()) }
            let header = NSMenuItem.sectionHeader(title: title)
            header.isEnabled = false
            m.addItem(header)
        }
        func addEntry(_ title: String, _ id: String) {
            let item = NSMenuItem(title: title, action: #selector(screenItemPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            // selectedSourceID 存裸 id，representedObject 带前缀：去前缀再比。
            item.state = repID(id) == engine.selectedSourceID ? .on : .off
            m.addItem(item)
        }
        let deviceScreens = sources.deviceScreens
        let deviceWindows = sources.deviceWindows
        if sources.screens.isEmpty && sources.windows.isEmpty {
            let hint = NSMenuItem(title: "⚠️ 未检测到屏幕/窗口 — 请在「系统设置 → 隐私与安全性 → 屏幕录制」中授权本应用，将自动刷新", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            m.addItem(hint)
        }
        let showDeviceSection = !deviceScreens.isEmpty || !deviceWindows.isEmpty || !sources.muxedDevices.isEmpty
        if showDeviceSection {
            addSection("连接的设备")
            for d in sources.muxedDevices { addEntry(d.name, "muxed:\(d.id)") }
            for d in deviceScreens { addEntry("\(d.name)  \(d.width)×\(d.height)", "screen:\(d.id)") }
            for w in deviceWindows { addEntry(w.name, "window:\(w.id)") }
        }
        addSection("显示器")
        for s in sources.screens where !deviceScreens.contains(where: { $0.id == s.id }) {
            addEntry("\(s.name)  \(s.width)×\(s.height)", "screen:\(s.id)")
        }
        addSection("窗口")
        for w in sources.windows where !deviceWindows.contains(where: { $0.id == w.id }) {
            addEntry(w.name, "window:\(w.id)")
        }
    }

    private func populateCameraMenu(_ m: NSMenu) {
        guard let engine else { return }
        let sources = engine.sources
        m.removeAllItems()
        addTitleItem(m, currentCameraTitle)
        let noneCam = NSMenuItem(title: "不使用摄像头", action: #selector(camItemPicked(_:)), keyEquivalent: "")
        noneCam.target = self
        noneCam.representedObject = ""
        noneCam.state = engine.selectedCameraID.isEmpty ? .on : .off
        m.addItem(noneCam)
        for c in sources.cameras where !c.isDevice {
            let item = NSMenuItem(title: c.name, action: #selector(camItemPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "camera:\(c.id)"
            item.state = c.id == engine.selectedCameraID ? .on : .off
            m.addItem(item)
        }
        for c in sources.deviceCameras {
            let item = NSMenuItem(title: c.name, action: #selector(camItemPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = "camera:\(c.id)"
            item.state = c.id == engine.selectedCameraID ? .on : .off
            m.addItem(item)
        }
        m.addItem(.separator())
        let mirrorHeader = NSMenuItem.sectionHeader(title: "镜像摄像头")
        mirrorHeader.isEnabled = false
        m.addItem(mirrorHeader)
        let mirrorItem = NSMenuItem(title: "开启水平镜像", action: #selector(toggleMirrorFromMenu(_:)), keyEquivalent: "")
        mirrorItem.target = self
        mirrorItem.state = currentMirrorState ? .on : .off
        m.addItem(mirrorItem)
    }

    private func populateAudioMenu(_ m: NSMenu) {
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
        m.removeAllItems()
        addTitleItem(m, currentAudioTitle)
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
    }

    /// 底栏布局菜单：分组小标题 + 录制中组内可切。
    private func populateLayoutMenu(_ m: NSMenu) {
        guard let engine else { return }
        m.removeAllItems()
        addTitleItem(m, engine.layout.menuName)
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
    }

    /// 为分段选单创建独立动作：菜单标题不触发，真实项目直接执行自己的动作。
    private func addChoice(in menu: NSMenu, title: String, object: Any, action: Selector, marked: Bool = false) {
        // 选中标记用原生 state（勾选列），不再往标题里塞 "✓ "：
        // 否则玻璃菜单里标题前缀和勾选列各画一个勾，出现双勾。
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.state = marked ? .on : .off
        it.target = self
        it.representedObject = object
        menu.addItem(it)
    }

    private func addHeader(in menu: NSMenu, title: String) {
        // 首项是 pullsDown 的隐藏标题项，不在它前面加分隔线。
        if menu.items.count > 1 { menu.addItem(.separator()) }
        let header = NSMenuItem.sectionHeader(title: title)
        header.isEnabled = false
        menu.addItem(header)
    }

    /// 按内存中保存的选项 id（编码/分辨率/帧率）重建菜单项并打勾。
    /// id 是持久化标识，文案只是 id 的映射；每次打开菜单都重填一遍，
    /// 杜绝残留勾选、多余条目和选区高亮。
    private func populateOutputMenu(_ m: NSMenu) {
        let saved = OutputSettingStore.current
        m.removeAllItems()
        addTitleItem(m, saved.menuName)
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
    }

    /// 打开瞬间整体重填：五个菜单统一走这里，勾选按 id 重打、条目不残留。
    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            guard let idx = [self.screenMenu, self.cameraMenu, self.audioMenu, self.layoutMenu, self.outputMenu]
                .firstIndex(where: { $0 === menu }) else { return }
            self.openMenus.insert(menu)
            switch idx {
            case 0: self.populateScreenMenu(menu)
            case 1: self.populateCameraMenu(menu)
            case 2: self.populateAudioMenu(menu)
            case 3: self.populateLayoutMenu(menu)
            default: self.populateOutputMenu(menu)
            }
            self.syncFieldTitles()
        }
    }

    /// 输出设置选框标题：用内存里保存的 id 查映射表得到「分辨率 · 帧率」
    /// （如「跟随源 · 30 fps」），不读任何配置文件。
    private func syncOutputBoxTitle() {
        let name = OutputSettingStore.current.menuName
        outputPop.setTitle(name)
        // pullsDown 按钮标题由首项（标题项）决定，同步改它。
        if let first = outputMenu?.items.first, !first.isSeparatorItem {
            first.title = name
        }
    }

    /// 菜单关闭后兜底：清掉打开跟踪，标题按 id 映射刷回固定格式。
    nonisolated func menuDidClose(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            self.openMenus.remove(menu)
            self.syncFieldTitles()
        }
    }

    @objc private func chooseExportDirectory() {
        guard !recording else { showToast("录制中不能更改该设置，请先停止录制"); return }
        (NSApp.delegate as? AppDelegate)?.mainWindowController?.openSettings()
    }
    @objc private func revealExportDirectory() {
        try? FileManager.default.createDirectory(at: ExportPath.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(ExportPath.directory)
    }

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
        let selected = sender.title
        currentAudioTitle = id.isEmpty ? "不使用麦克风" : selected
        rebuildMenus()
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
        if let m = outputMenu { populateOutputMenu(m) }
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
        // 标题与勾选就地刷新：不整体重建菜单，避免选择后标题/界面卡一下。
        syncOutputBoxTitle()
        if let m = outputMenu { populateOutputMenu(m) }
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
        rebuildMenus()
    }

    @objc private func toggleMirrorFromMenu(_ sender: NSMenuItem) {
        guard let engine else { return }
        currentMirrorState.toggle()
        engine.mirrorCamera = currentMirrorState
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
                        .foregroundColor: NSColor.disabledControlTextColor,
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
            pausedOffset = 0
            pauseStart = nil
        }
        recordModel.isRecording = isRecording
        recordModel.isPaused = false
        rebuildMenus()
        syncRecordTitle()
        if isRecording {
            recordStart = Date()
            let start = recordStart
            // .common 模式：拖窗/菜单跟踪期间计时不停跳。
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                let now = self.paused ? (self.pauseStart ?? Date()) : Date()
                self.elapsedSeconds = Int(now.timeIntervalSince(start) - self.pausedOffset)
                self.syncRecordTitle()
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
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
        if isPaused {
            pauseStart = Date()
        } else if let p = pauseStart {
            pausedOffset += Date().timeIntervalSince(p)
            pauseStart = nil
        }
        recordModel.isPaused = isPaused
    }

    func setMicLevel(_ v: Float) {
        // 电平表已按用户要求移除；保留入口给音频回调。
    }

    func setMixProgress(_ p: Double?) {
        mixText = p.map { "整理音频… \(Int($0 * 100))%" }
        syncRecordTitle()
    }
}

/// 自绘深色气泡：弱提醒文字，深色圆角底 + 白字。
@MainActor
final class ToastView: NSView {
    // 纯展示气泡：不吃事件，避免将来移入底栏时吞点击。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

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
