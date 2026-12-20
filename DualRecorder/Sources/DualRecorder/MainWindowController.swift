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
        window.appearance = NSAppearance(named: .darkAqua)
        window.minSize = NSSize(width: 1040, height: 540)
        window.maxSize = NSSize(width: 10000, height: 10000)
        window.center()
        super.init(window: window)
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
            // 画布停在底部控制条上方（控制条不再有整条玻璃底板，直接置于窗口背景上）
            canvas.bottomAnchor.constraint(equalTo: controlBar.topAnchor, constant: -4),

            controlBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            controlBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            controlBar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
        ])

        canvas.widthAnchor.constraint(equalTo: canvas.heightAnchor, multiplier: 16.0 / 9.0).priority = .defaultLow
    }

    private func setupEngine() {
        engine.sources.onSourcesChanged = { [weak self] in
            self?.controlBar.rebuildMenus()
        }
        engine.sources.onAVDevicesChanged = { [weak self] in self?.controlBar.rebuildMenus() }
        engine.onFirstFrame = { [weak self] in
            self?.canvas.placeholderVisible = false
            self?.engine.startRendering()
        }
        engine.onRecordingStateChanged = { [weak self] recording in
            self?.engine.sources.engineIdle = !recording
            self?.controlBar.setRecording(recording)
            self?.updateRecordMenuTitle(recording)
        }
        engine.onRecorderFinished = { [weak self] url, error in
            self?.handleFinished(url: url, error: error)
        }
        engine.onCaptureError = { [weak self] error in
            self?.showError(error)
        }
        controlBar.engine = engine
        mainMenus.engine = engine
        mainMenus.controlBar = controlBar
        controlBar.rebuildMenus()
        engine.startRendering()
        startAutomaticScan()
    }

    private var scanTimer: Timer?
    private func startAutomaticScan() {
        scanTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 扫描只读设备清单；不改 capture session、不调用渲染/录制或其文件句柄。
                await self.engine.sources.refreshPeriodically()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        scanTimer = timer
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

    private func updateRecordMenuTitle(_ recording: Bool) {
        recordMenuItem?.title = recording ? "停止录制" : "开始录制"
    }

    // MARK: - 完成回调

    private func handleFinished(url: URL, error: Error?) {
        if let error {
            showError(error)
            return
        }
        notifyRecorded(url: url)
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
        let alert = NSAlert(error: error)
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
        let name = "DualRecorder \(formatter.string(from: Date())).mov"
        return defaultOutputDirectory().appendingPathComponent(name)
    }
}

extension MainWindowController: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.list, .banner, .sound])
    }
}
