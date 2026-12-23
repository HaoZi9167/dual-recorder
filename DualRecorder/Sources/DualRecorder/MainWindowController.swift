import AppKit
import Carbon.HIToolbox
import UserNotifications

@MainActor
final class MainWindowController: NSWindowController {
    private let engine = Engine()
    private let canvas = CanvasView(frame: .zero)
    private let controlBar = ControlBar(frame: .zero)
    private let mainMenus = MainMenusController()
    private var recordMenuItem: NSMenuItem?
    private var pauseMenuItem: NSMenuItem?
    private var pendingTerminate = false
    private var pendingCloseAfterRecord = false

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1160, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Dual Recorder — 双通道录屏"
        // 标题栏与内容一体化：内容延伸到标题栏下方，红绿灯浮在预览区上。
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        // 不强制外观：跟随系统浅色 / 深色模式（观察者注册见 super.init 之后）。
        window.minSize = NSSize(width: 1040, height: 540)
        window.maxSize = NSSize(width: 10000, height: 10000)
        window.center()
        super.init(window: window)
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshWindowBackground()
        }
        window.delegate = self
        engine.sources.engineIdle = !engine.isRecording
        setupUI()
        setupEngine()
        setupMenu()
        alignTrafficLights()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(alignTrafficLights),
                       name: NSWindow.didResizeNotification, object: window)
        nc.addObserver(self, selector: #selector(alignTrafficLights),
                       name: NSWindow.didBecomeKeyNotification, object: window)
        DispatchQueue.main.async { [weak self] in self?.alignTrafficLights() }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 把系统红绿灯按钮对齐到标准窗口的边距（左/上各 18pt，间距 23pt，实测自访达窗口）。
    /// 透明标题栏 + fullSizeContentView 下系统默认会把按钮收到 8pt，需手动归位。
    @objc private func alignTrafficLights() {
        guard let window, let content = window.contentView else { return }
        let inset = NSSize(width: 16, height: 18) // 目标边距（含换算补偿），实测对齐 DeepSeek 窗口 15/17
        let spacing: CGFloat = 23
        let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let h = content.frame.height
        for (i, kind) in kinds.enumerated() {
            guard let button = window.standardWindowButton(kind), let superview = button.superview else { continue }
            let target = NSPoint(x: inset.width + CGFloat(i) * spacing, y: h - inset.height - button.frame.height)
            button.setFrameOrigin(superview.convert(target, from: content))
        }
    }

    private func setupUI() {
        guard let window else { return }
        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        refreshWindowBackground()
        window.contentView = content

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.engine = engine
        canvas.wantsLayer = true
        content.addSubview(canvas)

        controlBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(controlBar)

        NSLayoutConstraint.activate([
            // 内容在系统标题栏下方，避免遮挡红绿灯。
            canvas.topAnchor.constraint(equalTo: content.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            // 视频画布一直延伸到窗口底部；底栏整条玻璃浮在视频之上（透出模糊画面）。
            canvas.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            controlBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            controlBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            controlBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        // 鼠标移动/拖动时唤醒底栏（静止 2 秒自动隐藏，录制中不隐藏）。
        NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]) { [weak self] event in
            self?.controlBar.userActivity()
            return event
        }
        controlBar.userActivity()

        canvas.widthAnchor.constraint(equalTo: canvas.heightAnchor, multiplier: 16.0 / 9.0).priority = .defaultLow
    }

    private func setupEngine() {
        // 挂到引擎的合成回调上：不要覆盖 sources.onSourcesChanged，
        // 否则引擎内部的 validateSelectedSources（失效回退/提醒）会被顶掉。
        engine.onSourcesChanged = { [weak self] in
            self?.controlBar.rebuildMenus()
        }
        engine.onAVDevicesChanged = { [weak self] in
            self?.engine.applyDefaultsOnce()
            self?.controlBar.rebuildMenus()
        }
        engine.onFirstFrame = { [weak self] in
            self?.canvas.placeholderVisible = false
            self?.engine.startRendering()
        }
        engine.onRecordingStateChanged = { [weak self] recording in
            self?.engine.sources.engineIdle = !recording
            self?.controlBar.setRecording(recording)
            self?.controlBar.rebuildMenus()
            self?.updateRecordMenuTitle(recording)
            self?.updatePauseUI(false)
        }
        engine.onRecorderFinished = { [weak self] url, error in
            self?.handleFinished(url: url, error: error)
        }
        engine.onCaptureError = { [weak self] error in
            guard let self else { return }
            if self.engine.isRecording {
                // 源断开/writer 报错：尽量保住已录部分，收尾后离线混音。
                self.engine.stopRecording()
                self.showError(error, extra: "录制已中断，已录部分正在整理保存。")
            } else {
                self.showError(error)
            }
        }
        engine.onMicLevel = { [weak self] v in
            self?.controlBar.setMicLevel(v)
        }
        engine.onSourceInvalidated = { [weak self] wasRecording in
            guard let self else { return }
            self.controlBar.rebuildMenus()
            // 预览中源消失也要提醒，不能静默停在最后一帧。
            self.showSourceInvalidatedNotice(wasRecording: wasRecording)
        }
        engine.onPausedChanged = { [weak self] paused in
            self?.updatePauseUI(paused)
        }
        controlBar.engine = engine
        mainMenus.engine = engine
        mainMenus.controlBar = controlBar
        controlBar.rebuildMenus()
        engine.startRendering()
        startAutomaticScan()
    }

    /// 系统外观切换后刷新窗口背景（cgColor 是快照，需重设）。
    private func refreshWindowBackground() {
        guard let content = window?.contentView else { return }
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        controlBar.needsDisplay = true
    }

    private var scanTask: Task<Void, Never>?
    private func startAutomaticScan() {
        scanTask?.cancel()
        scanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                // 下拉菜单打开期间跳过本轮扫描：AV 设备发现同步跑在主线程，
                // 撞上菜单打开就会卡一下（表现为展开停顿、勾晚出来）。
                if self.controlBar.anyMenuOpen { continue }
                // 每秒强制全量扫描输入源（只读清单，不碰 capture session/渲染/录制）。
                // 用结构化并发循环而非 Timer：不依赖 RunLoop 模式，GUI 会话下也稳定触发。
                self.engine.sources.forceScan()
            }
        }
    }

    private func setupMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        let about = NSMenuItem(title: "关于 Dual Recorder", action: #selector(showAboutWindow), keyEquivalent: "")
        about.target = self
        appMenu.addItem(about)
        let showWin = NSMenuItem(title: "显示主窗口", action: #selector(menuShowMainWindow), keyEquivalent: "")
        showWin.target = self
        appMenu.addItem(showWin)
        appMenu.addItem(NSMenuItem.separator())
        let recordItem = NSMenuItem(title: "开始录制", action: #selector(menuToggleRecording), keyEquivalent: "r")
        recordItem.keyEquivalentModifierMask = [.option, .command]
        recordItem.target = self
        appMenu.addItem(recordItem)
        recordMenuItem = recordItem
        let pauseItem = NSMenuItem(title: "暂停录制", action: #selector(menuTogglePause), keyEquivalent: "p")
        pauseItem.keyEquivalentModifierMask = [.command, .option]
        pauseItem.target = self
        pauseItem.isHidden = true
        appMenu.addItem(pauseItem)
        pauseMenuItem = pauseItem
        let folder = NSMenuItem(title: "打开输出文件夹", action: #selector(openOutputFolder), keyEquivalent: "")
        folder.target = self
        appMenu.addItem(folder)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "退出 Dual Recorder", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        // 五个选项组作为独立顶级菜单（输入源/摄像头/音频输入/布局/输出设置）
        mainMenus.install(in: mainMenu)
        NSApp.mainMenu = mainMenu

        // 全局快捷键：⌘R 开始/停止录制
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "r",
               let self {
                self.controlBar.recordButtonClicked()
                return nil
            }
            return event
        }

        // 全局快捷键 ⌥⌘R：任何应用在前台都能开始/停止录制（Carbon 热键）。
        // 本应用在前台时由本地监视器/菜单项处理，热键回调跳过以避免双触发。
        GlobalHotKey.install(keyCode: UInt32(kVK_ANSI_R),
                             modifiers: UInt32(optionKey | cmdKey)) { [weak self] in
            guard let self else { return }
            if NSApp.isActive { return }
            self.controlBar.recordButtonClicked()
        }
    }

    @objc private func menuToggleRecording() {
        controlBar.recordButtonClicked()
    }

    @objc private func menuShowMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    @objc private func menuTogglePause() {
        engine.togglePause()
    }

    private func updatePauseUI(_ paused: Bool) {
        let recording = engine.isRecording
        pauseMenuItem?.isHidden = !recording
        pauseMenuItem?.title = paused ? "继续录制" : "暂停录制"
        controlBar.setPaused(paused)
    }

    var engineIsRecording: Bool { engine.isRecording }

    func requestTerminateAfterRecording() {
        pendingTerminate = true
        engine.stopRecording()
    }

    func syncFinishRecordingNow() {
        engine.syncFinishRecordingIfActive()
    }

    private func updateRecordMenuTitle(_ recording: Bool) {
        recordMenuItem?.title = recording ? "停止录制" : "开始录制"
    }

    // MARK: - 完成回调

    private func handleFinished(url: URL, error: Error?) {
        if let error {
            showError(error)
            return
        }
        // 离线混音：临时多轨文件 → 输出目录单音轨 mp4（视频 passthrough）。
        guard FileManager.default.fileExists(atPath: url.path) else {
            // 首帧都没录到：没有可整理的内容
            if engine.lastStopIsFinal { controlBar.rebuildMenus() }
            return
        }
        let isFinal = engine.lastStopIsFinal
        let dest = engine.finalOutputURL ?? url.deletingPathExtension().appendingPathExtension("mp4")
        let stem = dest.deletingPathExtension().lastPathComponent
        try? FileManager.default.createDirectory(at: ExportPath.directory, withIntermediateDirectories: true)
        if isFinal { controlBar.setMixProgress(0) }
        AudioMixdown.mix(source: url, destination: dest,
                         progress: isFinal ? { [weak self] p in
                             DispatchQueue.main.async { self?.controlBar.setMixProgress(p) }
                         } : nil) { [weak self] mixError in
            DispatchQueue.main.async {
                guard let self else { return }
                self.controlBar.setMixProgress(nil)
                NSLog("mixdown finished dest=%@ err=%@", dest.path, mixError?.localizedDescription ?? "nil")
                if let mixError {
                    // 后门：混音失败（磁盘满/编码器异常）把原始双轨文件移进输出目录，
                    // 明确告知「音频未合并」，绝不让一次崩溃变成一节课的崩溃。
                    let fallback = ExportPath.directory.appendingPathComponent("\(stem).mov")
                    try? FileManager.default.removeItem(at: fallback)
                    try? FileManager.default.moveItem(at: url, to: fallback)
                    self.notifyMixFailed(file: fallback)
                    return
                }
                try? FileManager.default.removeItem(at: url)
                if isFinal {
                    self.controlBar.rebuildMenus()
                    NSWorkspace.shared.activateFileViewerSelecting([dest])
                    self.notifyRecorded(url: dest)
                    if self.pendingTerminate {
                        self.pendingTerminate = false
                        NSApp.terminate(nil)
                        return
                    }
                    if self.pendingCloseAfterRecord {
                        self.pendingCloseAfterRecord = false
                        self.window?.close()
                    }
                }
            }
        }
    }

    private func notifyMixFailed(file: URL) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = "录制已保存（音频未合并）"
        content.body = "\(file.lastPathComponent) 已保存到输出目录，但混音失败，音轨未合并。"
        content.sound = .default
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        NSWorkspace.shared.activateFileViewerSelecting([file])
        controlBar.rebuildMenus()
    }

    private func notifyRecorded(url: URL) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            guard granted else {
                NSLog("录制完成，但系统通知未获授权: \(String(describing: error))")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "录制完成"
            content.body = "\(url.lastPathComponent) 已保存到输出目录。"
            content.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func showError(_ error: Error) {
        showError(error, extra: nil)
    }

    private func showError(_ error: Error, extra: String?) {
        let alert = NSAlert(error: error)
        if let extra { alert.informativeText += "\n\n\(extra)" }
        alert.informativeText += "\n\n请确认已在「系统设置 → 隐私与安全性」中授予本应用：\n屏幕录制、摄像头、麦克风权限。"
        alert.runModal()
    }

    /// 打开自定义「关于」窗口（含检查更新）。
    @objc private func showAboutWindow() {
        if AboutWindowController.shared == nil {
            AboutWindowController.shared = AboutWindowController()
        }
        NSApp.activate(ignoringOtherApps: true)
        AboutWindowController.shared?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func openOutputFolder() {
        let folder = Self.defaultOutputDirectory()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    func openSettings() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = ExportPath.directory
        panel.message = "选择录制文件的输出目录"
        panel.prompt = "选择此目录"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ExportPath.directory = url
        controlBar.rebuildMenus()
    }

    static func defaultOutputDirectory() -> URL {
        ExportPath.directory
    }

    static func defaultOutputURL() -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "DualRecorder \(formatter.string(from: Date())).mp4"
        return defaultOutputDirectory().appendingPathComponent(name)
    }
}

extension MainWindowController: NSWindowDelegate {
    /// 录制中关窗口守卫：拦住并给「停止录制并关闭 / 取消」。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard engine.isRecording else { return true }
        let alert = NSAlert()
        alert.messageText = "正在录制中"
        alert.informativeText = "关闭窗口会先停止录制并整理文件，已录部分会保留。"
        alert.addButton(withTitle: "停止录制并关闭")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            pendingCloseAfterRecord = true
            engine.stopRecording()
        }
        return false
    }
}

extension MainWindowController: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.list, .banner, .sound])
    }
}

extension MainWindowController {
    /// 源失效时的全窗口提示：压暗背景 + 居中文本面板，数秒后自动消失。
    /// 录制中失效说明录制已自动结束；仅预览时失效则提示已切回默认输入源。
    func showSourceInvalidatedNotice(wasRecording: Bool) {
        guard let window, let contentView = window.contentView else { return }
        let overlay = NoticeOverlay(
            title: wasRecording ? "录制已自动结束" : "输入源已失效",
            body: wasRecording
                ? "视频源已失效（设备拔出或窗口关闭），录制已自动结束并切换回默认输入源"
                : "视频源已失效（设备拔出或窗口关闭），已切换回默认输入源")
        overlay.alphaValue = 0
        overlay.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: contentView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            overlay.animator().alphaValue = 1
        }, completionHandler: {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.4
                    overlay.animator().alphaValue = 0
                }, completionHandler: {
                    overlay.removeFromSuperview()
                })
            }
        })
    }
}

/// 全窗口提示层：自绘压暗背景 + 居中圆角面板 + 白色标题/正文（不拦鼠标）。
@MainActor
final class NoticeOverlay: NSView {
    let title: String
    let body: String

    init(title: String, body: String) {
        self.title = title
        self.body = body
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0, alpha: 0.55).setFill()
        bounds.fill()
        let panel = NSRect(x: bounds.midX - bounds.width * 0.28,
                           y: bounds.midY - 46,
                           width: bounds.width * 0.56,
                           height: 92)
        let path = NSBezierPath(roundedRect: panel, xRadius: 14, yRadius: 14)
        NSColor(white: 0.12, alpha: 0.95).setFill()
        path.fill()
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 17, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor(white: 0.85, alpha: 1),
        ]
        let ts = title as NSString
        let bs = body as NSString
        let tsize = ts.size(withAttributes: titleAttrs)
        let bsize = bs.size(withAttributes: bodyAttrs)
        let titleY = panel.midY + bsize.height / 2 + 2
        ts.draw(at: NSPoint(x: panel.midX - tsize.width / 2, y: titleY), withAttributes: titleAttrs)
        bs.draw(at: NSPoint(x: panel.midX - bsize.width / 2, y: titleY - bsize.height - 10), withAttributes: bodyAttrs)
    }
}

