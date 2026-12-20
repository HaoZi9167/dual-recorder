import Foundation
import QuartzCore
import CoreGraphics

enum SourceKind: Hashable {
    case screen(String)   // display IDC
    case window(String)   // window ID
    case camera(String)   // uniqueID
    case mic(String)      // uniqueID
    case muxed(String)    // AVFoundation 复合设备视频（USB iOS 设备，QuickRecorder 同路径）
}

struct ScreenSource: Equatable, CustomStringConvertible {
    let id: String
    let name: String
    let width: Int
    let height: Int
    let isBuiltin: Bool
    var description: String { "\(id)|\(name)|\(width)×\(height)|\(isBuiltin)" }
}

struct WindowSource: Equatable, CustomStringConvertible {
    let id: String
    let name: String
    let appName: String
    let width: Int
    let height: Int
    var description: String { "\(id)|\(name)|\(width)×\(height)" }
}

struct CameraSource: Equatable, CustomStringConvertible {
    let id: String
    let name: String
    let isDevice: Bool   // 连接设备（iPhone/iPad/外接）的摄像头
    var description: String { "\(id)|\(name)|\(isDevice)" }
}

struct MicSource: Equatable, CustomStringConvertible {
    let id: String
    let name: String
    let isDevice: Bool
    var description: String { "\(id)|\(name)|\(isDevice)" }
}

enum SourceCatalog {
    /// 定时扫描只比较设备身份与名称；不触发采集、不重置选择、不发送屏幕授权弹窗。
    @MainActor
    static func snapshot(_ s: SourcesManager) -> String {
        func row<T: Equatable & CustomStringConvertible>(_ a: [T]) -> String {
            a.map(\.description).joined(separator: "\u{1F}")
        }
        return [row(s.cameras), row(s.mics), row(s.deviceCameras), row(s.deviceWindows), row(s.muxedDevices), row(s.deviceScreens)].joined(separator: "\u{1E}")
    }
}

/// 布局分组：录制中允许在组内两种布局之间切换，跨组不允许。
enum LayoutSection { case pip, split }

enum LayoutMode: String, CaseIterable {
    case pip        // 屏幕全屏 + 摄像头角落画中画
    case cameraFull // 摄像头全屏 + 屏幕角落小窗
    case splitLR    // 左右分屏
    case splitTB    // 上下分屏

    var section: LayoutSection {
        switch self {
        case .pip, .cameraFull: return .pip
        case .splitLR, .splitTB: return .split
        }
    }

    var menuName: String {
        switch self {
        case .pip: return "屏幕全屏 + 画中画"
        case .splitLR: return "左右分屏"
        case .splitTB: return "上下分屏"
        case .cameraFull: return "摄像头全屏 + 小窗"
        }
    }
}

enum Corner: String, CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight

    var opposite: Corner {
        switch self {
        case .bottomRight: return .topLeft
        case .bottomLeft: return .topRight
        case .topRight: return .bottomLeft
        case .topLeft: return .bottomRight
        }
    }

    var menuName: String {
        switch self {
        case .topLeft: return "左上"
        case .topRight: return "右上"
        case .bottomLeft: return "左下"
        case .bottomRight: return "右下"
        }
    }
}

/// 画中画小窗的浮层状态（位置 + 大小）。
/// 预览层与合成器共用同一份，录制过程中拖动/缩放会立即反映到输出视频里。
enum PiPPosition {
    /// 归一化位置：左上角为 (0,0)，右下角为 (1,1)；表示小窗左上角在可用移动范围内的比例。
    static var normalized: CGPoint = CGPoint(x: 1, y: 1)
    /// 归一化宽度：小窗宽度占画布宽度的比例。
    static var widthScale: CGFloat = 0.26 { didSet { widthScale = maxWidthScale } }

    /// 画中画的宽度固定；仅允许拖动位置。
    static let minWidthScale: CGFloat = 0.26
    static let maxWidthScale: CGFloat = 0.26
    private static let defaultWidthScale: CGFloat = 0.26
    /// 松手时小窗左上角离视口可用角落足够近，磁吸到该角落。
    static let snapThreshold: CGFloat = 56
    /// 当前吸附的角落；nil 表示自由浮动。
    static var snappedCorner: Corner?

    /// 兼容旧版角落枚举（初始化/切换布局来源）
    static var corner: Corner = .bottomRight

    // MARK: - 弹簧模型
    //
    // 拖动过程中就持续做弹簧积分：目标 (normalized, widthScale) 每次鼠标移动更新，
    // 小窗自身按阻尼振子逐步追随目标。松手后只用「当前的位移 + 当前速度」继续解到静止，
    // 因此视觉上连续（不回跳、不重播），并且带出 Apple 手感（CASpringAnimation 感知参数换算）。
    //
    // 状态是静态全局共享：预览层（CanvasView）和合成器（Compositor）共用同一份。

    private static var mass = 1.0
    private static var stiffness = 190.0
    private static var damping = 32.0
    private static var springActive = false
    /// 供 UI 判断弹簧是否还在收敛（用于驱动画布重绘的短定时器）。
    static func isAnimating() -> Bool { springActive }

    // 每个自由度的实时状态
    private static var liveX: Double = 1, liveY: Double = 1, liveVX: Double = 0, liveVY: Double = 0
    private static var liveScale: Double = 0.26, liveScaleV: Double = 0
    private static var lastEval: CFTimeInterval = 0
    private static var lastTarget: CGPoint = CGPoint(x: 1, y: 1)
    private static var lastTargetTime: CFTimeInterval = 0
    private static var configuredForMoving = false
    /// 较高阻尼的 Apple spring：感知时长 0.44 秒，bounce 0.08（ζ≈0.92）。
    static let perceptualDuration: Double = 0.44
    static let bounce: CGFloat = 0.08
    static var isDragging = false

    /// Apple CASpringAnimation 感知参数，换算为同源的弹簧质量、刚度与阻尼。
    static func configureSpring(perceptualDuration: Double, bounce: CGFloat) {
        let a = CASpringAnimation(perceptualDuration: perceptualDuration, bounce: bounce)
        mass = max(Double(a.mass), 1e-3)
        stiffness = max(Double(a.stiffness), 1e-3)
        damping = max(Double(a.damping), 0)
    }

    /// 当前要绘制的状态（预览与合成器共用）。每次调用都会把弹簧积分到 now。
    static func current(at time: CFTimeInterval? = nil) -> (position: CGPoint, widthScale: CGFloat) {
        let now = time ?? CACurrentMediaTime()
        if springActive && !isDragging && snappedCorner == nil && max(abs(normalized.x - lastTarget.x), abs(normalized.y - lastTarget.y)) < 1e-5
            && max(abs(liveX - Double(normalized.x)), abs(liveY - Double(normalized.y))) < 1e-4 {
            liveX = Double(normalized.x); liveY = Double(normalized.y)
            liveVX = 0; liveVY = 0
            lastEval = now
            springActive = false
            return (normalized, widthScale)
        }
        advance(to: now)
        return (CGPoint(x: liveX, y: liveY), CGFloat(liveScale))
    }

    /// 把弹簧向前积分到 now。仅在拖动/回稳期间启用；静止时直接跟目标。
    private static func advance(to now: CFTimeInterval) {
        guard springActive else {
            liveX = Double(normalized.x); liveY = Double(normalized.y)
            liveScale = Double(widthScale)
            liveVX = 0; liveVY = 0; liveScaleV = 0
            lastEval = now
            return
        }
        var dt = now - lastEval
        if dt < 0 { dt = 0 }
        if dt > 0.25 { dt = 0.25 }   // 防止切后台回来后跳跃
        // 小步长积分（RK2 半隐式）保证低帧率下也稳定
        let steps = max(1, Int((dt / (1.0 / 240.0)).rounded(.up)))
        let h = dt / Double(steps)
        for _ in 0..<steps {
            springStep(h: h)
        }
        lastEval = now
    }

    private static func springStep(h: Double) {
        let tx = Double(normalized.x), ty = Double(normalized.y), ts = Double(widthScale)
        // 半隐式欧拉：v += (k*(target-x) - c*v)/m * h ; x += v*h
        let k = stiffness, c = damping, m = mass
        let ax = (k * (tx - liveX) - c * liveVX) / m
        let ay = (k * (ty - liveY) - c * liveVY) / m
        let as_ = (k * (ts - liveScale) - c * liveScaleV) / m
        liveVX += ax * h; liveVY += ay * h; liveScaleV += as_ * h
        // 限幅：半隐式欧拉在极端参数下会发散成 NaN（小窗直接消失），当前参数离危险区很远，加扶手防未来风险。
        liveVX = min(max(liveVX, -1e4), 1e4)
        liveVY = min(max(liveVY, -1e4), 1e4)
        liveScaleV = min(max(liveScaleV, -1e4), 1e4)
        liveX += liveVX * h; liveY += liveVY * h; liveScale += liveScaleV * h
        // 限制范围
        liveX = min(max(liveX, 0), 1); liveY = min(max(liveY, 0), 1)
        liveScale = min(max(liveScale, Double(minWidthScale)), Double(maxWidthScale))
        // 收敛判定
        if abs(tx - liveX) < 1e-4 && abs(ty - liveY) < 1e-4 && abs(ts - liveScale) < 1e-4
            && abs(liveVX) < 1e-3 && abs(liveVY) < 1e-3 && abs(liveScaleV) < 1e-3 {
            liveX = tx; liveY = ty; liveScale = ts
            liveVX = 0; liveVY = 0; liveScaleV = 0
            springActive = false
        }
    }

    /// 拖动中每帧调用：更新目标位置（归一化），并让弹簧以当前速度继续追随。
    static func follow(target: CGPoint, time: CFTimeInterval? = nil,
                       perceptualDuration: Double = PiPPosition.perceptualDuration,
                       bounce: CGFloat = PiPPosition.bounce) {
        let now = time ?? CACurrentMediaTime()
        if perceptualDuration != PiPPosition.perceptualDuration || bounce != PiPPosition.bounce {
            configureSpring(perceptualDuration: perceptualDuration, bounce: bounce)
            configuredForMoving = false
        } else if !configuredForMoving {
            configureSpring(perceptualDuration: perceptualDuration, bounce: bounce)
            configuredForMoving = true
        }
        _ = current(at: now)
        // 速度取最近两次目标的差，让松手时保留方向速度
        let dt = max(1.0 / 240.0, now - lastTargetTime)
        let clamped = CGPoint(x: min(max(target.x, 0), 1), y: min(max(target.y, 0), 1))
        let newVX = Double(clamped.x - lastTarget.x) / dt
        let newVY = Double(clamped.y - lastTarget.y) / dt
        lastTarget = target
        lastTargetTime = now
        normalized = clamped
        springActive = true
        // 用上一时刻的速度作为本次起点，避免速度断层
        let blend = 0.35
        liveVX = liveVX * (1 - blend) + newVX * blend
        liveVY = liveVY * (1 - blend) + newVY * blend
    }

    /// 缩放拖动中：更新目标宽度，并保持速度连续。
    static func followScale(_ scale: CGFloat, time: CFTimeInterval? = nil) {
        let now = time ?? CACurrentMediaTime()
        configureSpring(perceptualDuration: 0.22, bounce: 0.25)
        _ = current(at: now)
        let dt = max(1.0 / 240.0, now - lastTargetTime)
        let newV = (Double(scale) - Double(widthScale)) / dt
        widthScale = min(max(scale, minWidthScale), maxWidthScale)
        lastTargetTime = now
        springActive = true
        liveScaleV = liveScaleV * 0.65 + newV * 0.35
    }

    /// 松手：从当前实时状态和当前速度直接收敛到目标（不回跳、不重播）。
    static func release(time: CFTimeInterval? = nil) {
        let now = time ?? CACurrentMediaTime()
        configureSpring(perceptualDuration: PiPPosition.perceptualDuration, bounce: PiPPosition.bounce)
        configuredForMoving = true
        _ = current(at: now)  // 确保 live 推到 now
        liveScale = Double(maxWidthScale)
        liveScaleV = 0
        lastEval = now
        springActive = true
    }

    /// 计算吸附到某角落后的状态。
    static func snappedState(corner: Corner, canvasSize: CGSize) -> (position: CGPoint, widthScale: CGFloat) {
        let scale = min(max(widthScale, minWidthScale), maxWidthScale)
        let (minX, maxX, minY, maxY) = availableRange(scale: scale, canvasSize: canvasSize)
        let x: CGFloat
        let y: CGFloat
        switch corner {
        case .topLeft: x = minX; y = maxY
        case .topRight: x = maxX; y = maxY
        case .bottomLeft: x = minX; y = minY
        case .bottomRight: x = maxX; y = minY
        }
        let nx = maxX > minX ? (x - minX) / (maxX - minX) : 0
        let ny = maxY > minY ? (maxY - y) / (maxY - minY) : 0
        return (CGPoint(x: nx, y: ny), scale)
    }

    /// 以右下角为锚点调整宽度：按同一画布几何计算左上角，保留右下角不动。
    static func resizeAnchoredBottomRight(widthScale newScale: CGFloat, canvasSize: CGSize) -> (position: CGPoint, widthScale: CGFloat) {
        let currentState = current()
        let oldScale = currentState.widthScale
        let oldRange = availableRange(scale: oldScale, canvasSize: canvasSize)
        let oldX = oldRange.minX + (oldRange.maxX - oldRange.minX) * min(max(currentState.position.x, 0), 1)
        let oldY = oldRange.maxY - (oldRange.maxY - oldRange.minY) * min(max(currentState.position.y, 0), 1)
        let oldRight = oldX + canvasSize.width * oldScale
        let oldBottom = oldY
        let scale = min(max(newScale, minWidthScale), maxWidthScale)
        let newRange = availableRange(scale: scale, canvasSize: canvasSize)
        let newX = min(max(oldRight - canvasSize.width * scale, newRange.minX), newRange.maxX)
        let newY = min(max(oldBottom, newRange.minY), newRange.maxY)
        let nx = newRange.maxX > newRange.minX ? (newX - newRange.minX) / (newRange.maxX - newRange.minX) : 0
        let ny = newRange.maxY > newRange.minY ? (newRange.maxY - newY) / (newRange.maxY - newRange.minY) : 0
        return (CGPoint(x: nx, y: ny), scale)
    }

    static func availableRange(scale: CGFloat, canvasSize: CGSize) -> (minX: CGFloat, maxX: CGFloat, minY: CGFloat, maxY: CGFloat) {
        let w = canvasSize.width * scale
        let h = w * 9.0 / 16.0
        let margin = canvasSize.width * 0.02
        let minX = margin
        return (minX, max(minX, canvasSize.width - w - margin), margin, max(margin, canvasSize.height - h - margin))
    }

    /// 小窗左上角距离四个角落最近的一个（若在阈值内）。
    static func nearestSnapCorner(position: CGPoint, widthScale scale: CGFloat, canvasSize: CGSize, threshold: CGFloat = snapThreshold) -> Corner? {
        let range = availableRange(scale: scale, canvasSize: canvasSize)
        let x = range.minX + (range.maxX - range.minX) * min(max(position.x, 0), 1)
        let y = range.maxY - (range.maxY - range.minY) * min(max(position.y, 0), 1)
        let candidates: [(Corner, CGFloat)] = [
            (.topLeft, hypot(x - range.minX, y - range.maxY)),
            (.topRight, hypot(x - range.maxX, y - range.maxY)),
            (.bottomLeft, hypot(x - range.minX, y - range.minY)),
            (.bottomRight, hypot(x - range.maxX, y - range.minY)),
        ]
        guard let best = candidates.min(by: { $0.1 < $1.1 }), best.1 <= threshold else { return nil }
        return best.0
    }

    /// 缩放后恢复吸附（若此前已吸附），保持靠边。
    static func reapplySnapAfterResize(canvasSize: CGSize) {
        guard let c = snappedCorner else { return }
        let st = snappedState(corner: c, canvasSize: canvasSize)
        follow(target: st.position)
        followScale(st.widthScale)
    }

    static func applySnap(corner: Corner, canvasSize: CGSize, time: CFTimeInterval = CACurrentMediaTime()) {
        snappedCorner = corner
        let st = snappedState(corner: corner, canvasSize: canvasSize)
        normalized = st.position
        widthScale = st.widthScale
        // 从当前实时状态向吸附点弹簧靠拢
        configureSpring(perceptualDuration: PiPPosition.perceptualDuration, bounce: PiPPosition.bounce)
        configuredForMoving = true
        springActive = true
        lastTarget = st.position
        lastTargetTime = time
        lastEval = time
        liveVX = 0; liveVY = 0; liveScaleV = 0
    }

    /// 在自由拖动中解除吸附（拖离角落时）。
    static func clearSnap() {
        snappedCorner = nil
    }

    /// 立即定位（不带动画），用于初始化/切换来源。
    static func setImmediately(position: CGPoint, heightScale widthScale: CGFloat) {
        springActive = false
        normalized = position
        self.widthScale = widthScale
        liveX = Double(position.x); liveY = Double(position.y)
        liveScale = Double(widthScale)
        liveVX = 0; liveVY = 0; liveScaleV = 0
        lastEval = CACurrentMediaTime()
        lastTarget = position
        lastTargetTime = lastEval
    }
}

enum ResOption: String, CaseIterable {
    case h720 = "720p"
    case h1080 = "1080p"
    case h1440 = "1440p"
    case source = "跟随源"

    var menuName: String { rawValue == "跟随源" ? "跟随源分辨率" : rawValue }

    var height: Int? {
        switch self {
        case .h720: return 720
        case .h1080: return 1080
        case .h1440: return 1440
        case .source: return nil
        }
    }
}

/// 视频编码：默认 H.265（同画质体积约减半），可切回 H.264 保兼容。
enum VideoCodec: String, CaseIterable {
    case h265
    case h264

    var menuName: String {
        switch self {
        case .h265: return "H.265 / HEVC（默认，省空间）"
        case .h264: return "H.264（兼容优先）"
        }
    }
}

/// 「输出设置」：分辨率 × 帧率 的组合选项（菜单显示如「1080p · 30 fps」）。
struct OutputSetting: Hashable {
    let res: ResOption
    let fps: Int

    var menuName: String {
        let r = res == .source ? "跟随源" : res.rawValue
        return "\(r) · \(fps) fps"
    }

    static let presets: [OutputSetting] = {
        let fpsList = [30, 60]
        let resList: [ResOption] = [.h720, .h1080, .h1440, .source]
        var out: [OutputSetting] = []
        for r in resList {
            for f in fpsList { out.append(OutputSetting(res: r, fps: f)) }
        }
        return out
    }()
}

/// 输出设置（分辨率 + 帧率）持久化：记住用户上一次的选择，启动时恢复。
enum OutputSettingStore {
    private static let resKey = "outputResolution"
    private static let fpsKey = "outputFrameRate"
    private static let codecKey = "outputVideoCodec"
    static let defaultSetting = OutputSetting(res: .h1080, fps: 30)

    static var current: OutputSetting {
        get {
            let resRaw = UserDefaults.standard.string(forKey: resKey) ?? ""
            let res = ResOption(rawValue: resRaw) ?? defaultSetting.res
            let fps = UserDefaults.standard.integer(forKey: fpsKey)
            let validFPS = fps > 0 ? fps : defaultSetting.fps
            return OutputSetting(res: res, fps: validFPS)
        }
        set {
            UserDefaults.standard.set(newValue.res.rawValue, forKey: resKey)
            UserDefaults.standard.set(newValue.fps, forKey: fpsKey)
        }
    }

    /// 视频编码：默认 H.265。
    static var codec: VideoCodec {
        get { VideoCodec(rawValue: UserDefaults.standard.string(forKey: codecKey) ?? "") ?? .h265 }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: codecKey) }
    }
}
