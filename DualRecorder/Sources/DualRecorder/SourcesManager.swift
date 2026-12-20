import AppKit
import AVFoundation
import ScreenCaptureKit

@MainActor
final class SourcesManager: NSObject {
    private(set) var cameras: [CameraSource] = []
    private(set) var mics: [MicSource] = []
    private(set) var screens: [ScreenSource] = []
    private(set) var windows: [WindowSource] = []
    /// USB 连接的 iOS 设备（摄像头通道 + 可能的设备画面）
    private(set) var deviceCameras: [CameraSource] = []
    private(set) var deviceScreens: [ScreenSource] = []
    /// 通过系统镜像功能接入的设备画面（以窗口形式出现）
    private(set) var deviceWindows: [WindowSource] = []
    /// USB 复合设备（QuickRecorder 同路径：externalUnknown + muxed）
    private(set) var muxedDevices: [CameraSource] = []

    var onSourcesChanged: (() -> Void)?
    var onAVDevicesChanged: (() -> Void)?
    private var retryCount = 0
    private var permissionRequested = false

    override init() {
        super.init()
    }

    /// 首次启动与重新打开窗口时扫描，允许请求权限；定时刷新只走 refreshAVDevicesOnly。
    func refresh() {
        refreshAVDevices()
        requestScreenPermissionIfNeeded()
        Task { await refreshScreenContent(includeWindows: true) }
        beginPeriodicRefresh()
    }

    func refreshPeriodically() async {
        guard let generation = refreshGeneration else { return }
        let before = SourceCatalog.snapshot(self)
        refreshAVDevices()
        guard SourceCatalog.snapshot(self) != before else { return }
        if Task.isCancelled || generation != refreshGeneration { return }
        if !isRecording { requestScreenRefresh() }
        onAVDevicesChanged?()
    }

    private var refreshGeneration: Int?
    private var refreshTask: Task<Void, Never>?
    private var lastAccessRequest = -100.0

    func beginPeriodicRefresh() {
        cancelPeriodicRefresh()
        let generation = (refreshGeneration ?? 0) + 1
        refreshGeneration = generation
        scheduleRefresh(generation: generation)
    }

    func cancelPeriodicRefresh() {
        refreshGeneration = nil
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func scheduleRefresh(generation: Int) {
        scheduleNextRefresh(generation: generation)
    }

    private func scheduleNextRefresh(generation: Int) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, self.refreshGeneration == generation,
                  let running = self.screenRefreshTask else { return }
            await running.value
            guard !Task.isCancelled, self.refreshGeneration == generation else { return }
            if !self.isRecording { self.requestScreenRefresh() }
            self.scheduleNextRefresh(generation: generation)
        }
    }

    private func screenAccessAllowed() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        // 权限提示由用户处理，自动扫描不对提示反复触发。
        if CACurrentMediaTime() - lastAccessRequest > 15 {
            lastAccessRequest = CACurrentMediaTime()
            CGRequestScreenCaptureAccess()
        }
        return false
    }

    /// 未授权屏幕录制时弹系统授权框（原生 TCC 通道）
    private func requestScreenPermissionIfNeeded() {
        guard !permissionRequested else { return }
        permissionRequested = true
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
    }

    // MARK: - 摄像头 / 麦克风

    private func refreshAVDevices() {
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .external,
            .continuityCamera,
        ]
        let videoDisc = AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: .unspecified)
        var cams: [CameraSource] = []
        for d in videoDisc.devices {
            let isDevice = d.deviceType == .external || d.deviceType == .continuityCamera
            cams.append(CameraSource(id: d.uniqueID, name: d.localizedName, isDevice: isDevice))
        }
        cameras = cams

        let audioDisc = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInMicrophone, .external], mediaType: .audio, position: .unspecified)
        var ms: [MicSource] = []
        for d in audioDisc.devices {
            let isDevice = d.deviceType == .external || d.deviceType == .continuityCamera
            ms.append(MicSource(id: d.uniqueID, name: d.localizedName, isDevice: isDevice))
        }
        mics = ms

        deviceCameras = cams.filter { $0.isDevice }

        let muxedTypes: [AVCaptureDevice.DeviceType] = [.externalUnknown]
        let muxedDisc = AVCaptureDevice.DiscoverySession(
            deviceTypes: muxedTypes, mediaType: .muxed, position: .unspecified)
        muxedDevices = muxedDisc.devices.map {
            CameraSource(id: $0.uniqueID, name: $0.localizedName, isDevice: true)
        }
    }

    // MARK: - 屏幕 / 窗口

    private var screenRefreshTask: Task<Void, Never>?

    private func requestScreenRefresh() {
        guard let generation = refreshGeneration, screenRefreshTask == nil else { return }
        screenRefreshTask = Task { [weak self] in
            defer { self?.screenRefreshTask = nil }
            guard let self else { return }
            await self.refreshScreenContent(includeWindows: self.engineIdle && !self.isRecording)
            guard self.refreshGeneration == generation else { return }
            if self.screens.isEmpty && self.windows.isEmpty {
                try? await Task.sleep(for: .seconds(3))
                guard self.refreshGeneration == generation, self.engineIdle, !self.isRecording else { return }
                await self.refreshScreenContent(includeWindows: true)
            }
        }
    }

    /// 仅由录制状态控制：录制时列表不再请求屏幕含窗口枚举，不重启任何采集会话。
    var engineIdle = true {
        didSet {
            guard oldValue != engineIdle, engineIdle else { return }
            requestScreenRefresh()
        }
    }

    var isRecording = false {
        didSet { if !isRecording { requestScreenRefresh() } }
    }

    private func refreshScreenContent(includeWindows: Bool) async {
        guard screenAccessAllowed() else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            var ss: [ScreenSource] = []
            let mainDisplayID = CGMainDisplayID()
            for d in content.displays {
                let isMain = d.displayID == mainDisplayID
                let name = isMain ? "主屏幕" : "显示器 \(d.displayID)"
                ss.append(ScreenSource(
                    id: "\(d.displayID)", name: name,
                    width: d.width, height: d.height, isBuiltin: isMain))
            }
            screens = ss

            var ws: [WindowSource] = []
            if includeWindows {
            // 只列真实可录的窗口：前端可见、尺寸大于 40pt，排除桌面小组件、通知中心、
            // Dock、菜单栏、状态栏、系统覆盖层等非窗口条目（与 QuickRecorder 的过滤思路一致）。
            let excludedBundleIDs: Set<String> = [
                "", "com.apple.dock", "com.apple.controlcenter", "com.apple.notificationcenterui",
                "com.apple.systemuiserver", "com.apple.WindowManager", "com.apple.wallpaperagent",
                "com.apple.WindowServer", "com.apple.screencaptureui",
            ]
            let excludedApps: Set<String> = [
                "Dock", "Window Server", "WindowManager", "Wallpaper", "SystemUIServer",
                "Control Center", "Notification Center", "通知中心", "系统设置", "登录窗口",
                "桌面", "Desktop", "Spotlight",
            ]
            for w in content.windows {
                guard w.isOnScreen,
                      w.frame.width > 40, w.frame.height > 40 else { continue }
                guard let title = w.title, !title.isEmpty,
                      title != "Window", !title.contains("Item-0") else { continue }
                let bundleID = w.owningApplication?.bundleIdentifier ?? ""
                let owningApp = w.owningApplication?.applicationName ?? "未知应用"
                if excludedBundleIDs.contains(bundleID) || excludedApps.contains(owningApp) { continue }
                // iPhone 镜像属于 macOS 软件窗口；与 USB muxed 复合设备区分。
                if owningApp == "iPhone 镜像" || bundleID == "com.apple.ScreenContinuity" { continue }
                // 系统桌面/窗口管理器的小组件（如 .widget 后缀、Display 1 Backstop 等）不列
                if title.contains(".widget") || title.hasPrefix("Display ") && title.hasSuffix(" Backstop") { continue }
                ws.append(WindowSource(
                    id: "\(w.windowID)", name: "\(owningApp) — \(title)",
                    appName: owningApp, width: Int(w.frame.width), height: Int(w.frame.height)))
            }
            }
            guard !Task.isCancelled, refreshGeneration != nil else { return }
            windows = ws

            classifyDevices()
            onSourcesChanged?()
        } catch {
            NSLog("ScreenCaptureKit 枚举失败: \(error)")
        }
    }


    /// 把名字里带设备特征的画面归类到「连接设备」分组
    private func classifyDevices() {
        // 仅硬件枚举出的 USB 复合设备属于设备分组；软件窗口名称不能决定来源。
        deviceScreens = []
        deviceWindows = []
    }
}
