import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import ScreenCaptureKit

/// 总协调者：源管理 + 屏幕采集 + 摄像头/麦克风会话 + 合成 + 录制
@MainActor
final class Engine: NSObject {
    let sources = SourcesManager()
    let capturer = ScreenCapturer()
    let compositor = Compositor()
    let muxedCapturer = MuxedDeviceCapturer()

    var layout: LayoutMode = .pip
    var corner: Corner = .bottomRight
    var resOption: ResOption = OutputSettingStore.current.res
    var frameRate: Int = OutputSettingStore.current.fps
    /// 默认录制系统音频：录课时顺带把课件声音录进去，少一个开关少一个问题。
    var captureSystemAudio = true
    /// 默认开启摄像头镜像（可在底栏取消勾选）。
    var mirrorCamera = true

    private(set) var isRecording = false
    private(set) var outputURL: URL?
    private var recorder: Recorder?

    // 摄像头 / 麦克风会话
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "dualrecorder.session")
    private var cameraInput: AVCaptureDeviceInput?
    private var micInput: AVCaptureDeviceInput?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var sessionConfigured = false
    private(set) var selectedSourceID = ""
    private(set) var selectedCameraID = ""
    private(set) var micInputID: String?
    private(set) var muxedDeviceID: String?
    private(set) var isMuxedSource = false

    // 最新帧缓存
    private let frameLock = NSLock()
    private var _cameraFrame: CVPixelBuffer?
    // 画中画小窗出现/消失动画进度（0 消失 → 1 完全出现）。
    private var pipAnim = 0.0
    private var pipAnimTarget = 0.0
    // 切摄像头后等「新相机的第一帧」到达再放出现动画：
    // 否则动画期间小窗里是上一会话的冻结旧帧（用户可见内容不实时）。
    private var cameraGatePending = false
    private var cameraGateOpenAt = 0.0
    // 切换摄像头：先播旧小窗缩隐动画，收敛到位后再换源并播出现动画。
    private var pendingCameraSwitch: String?
    private var _cameraInputID: String?
    private var _micInputID: String?
    private var renderTimer: Timer?
    private var didDeliverFirstFrame = false
    /// 渲染节流与录制起点的挂钟时间戳。
    private var lastCompositeTime: CFTimeInterval = 0
    private var recordStartT: CFTimeInterval = 0
    /// 录制期间冻结的输出画布尺寸：源中途旋转/换分辨率时，
    /// 新画面按原宽高比 letterbox 进该画布（保留黑边），避免被拉伸。
    private var recordingCanvas: (Int, Int)?

    // 录制生命周期：临时中间文件 + 最终文件名、暂停/分段、录前自检与电平/缩略图
    private var writerStarted = false
    private var isPaused = false
    /// 暂停累计时长（秒）：pts 统一扣除，暂停区间在成片中直接跳过（拼接而非留洞）。
    private var pausedAccum: CFTimeInterval = 0
    private var pauseStartT: CFTimeInterval = 0
    private var segmentIndex = 1
    private var segmentTimer: Timer?
    private var lastFrameT: CFTimeInterval = 0
    private var lastMicLevelT: CFTimeInterval = 0
    private var micLevelCount = 0
    private var currentTempURL: URL?
    private(set) var finalOutputURL: URL?
    /// 最近一次收尾是否为最终停止（分段收尾为 false，主窗口据此决定是否弹通知/访达）。
    private(set) var lastStopIsFinal = true

    var hasAnySource: Bool { !selectedSourceID.isEmpty || !selectedCameraID.isEmpty }

    var onSourcesChanged: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    var onRecordingStateChanged: ((Bool) -> Void)?
    var onRecorderFinished: ((URL, Error?) -> Void)?
    var onCaptureError: ((Error) -> Void)?
    /// 所选视频源失效（设备拔出/窗口关闭）时回调；参数为「失效时是否正在录制」。
    var onSourceInvalidated: ((Bool) -> Void)?
    /// 设备清单变化时供 UI 刷新；校验回退仍由引擎内部执行。
    var onAVDevicesChanged: (() -> Void)?
    var onMicLevel: ((Float) -> Void)?
    var onPausedChanged: ((Bool) -> Void)?

    override init() {
        super.init()
        sources.onSourcesChanged = { [weak self] in
            self?.onSourcesChanged?()
            self?.applyDefaultsOnce()
            self?.validateSelectedSources()
        }
        sources.onAVDevicesChanged = { [weak self] in
            self?.onAVDevicesChanged?()
            self?.validateSelectedSources()
        }
        capturer.onScreenFrame = { [weak self] pb in self?.setScreenFrame(pb) }
        capturer.onSystemAudio = { [weak self] sb in self?.recorder?.appendSystemAudio(sb) }
        capturer.onStreamError = { [weak self] err in
            guard let self else { return }
            // 源消失（窗口关闭/设备拔出）引发的流错误：走失效回退+提醒，
            // 不弹权限式告警（模态框会阻塞主线程，回退永远轮不到执行）。
            let alive = self.isAnySelectedSourceAlive()
            self.validateSelectedSources()
            if alive { self.onCaptureError?(err) }
        }
        muxedCapturer.onPreviewChanged = { [weak self] in
            Task { @MainActor [weak self] in self?.renderTick() }
        }
        muxedCapturer.onAudio = { [weak self] sb in
            DispatchQueue.main.async { self?.recorder?.appendMuxedAudio(sb) }
        }
        videoOutput.setSampleBufferDelegate(self, queue: DispatchQueue(label: "dualrecorder.video"))
        audioOutput.setSampleBufferDelegate(self, queue: DispatchQueue(label: "dualrecorder.audio"))
        sources.refresh()
    }

    // MARK: - 帧入口

    private func setScreenFrame(_ pb: CVPixelBuffer) {
        // 屏幕帧仅缓存，合成由渲染循环驱动
    }

    private func setCameraFrame(_ pb: CVPixelBuffer) {
        frameLock.lock()
        if cameraGatePending, CACurrentMediaTime() >= cameraGateOpenAt {
            cameraGatePending = false
        }
        _cameraFrame = pb
        frameLock.unlock()
    }

    /// 打开即就绪：首次扫描时默认选主屏 + 内置摄像头 + 内置麦克风，
    /// 用户唯一要做的动作是「按录制」。
    func applyDefaultsOnce() {
        guard !isRecording else { return }
        // 扫描是异步的：屏幕和摄像头谁先到就先选谁，后到的补选。
        // 不靠「只跑一次」的标记，靠各槽位是否为空判断，避免先到的源把机会用光。
        guard !sources.screens.isEmpty || !sources.cameras.isEmpty else { return }
        // 默认只选屏幕：摄像头与麦克风默认「不使用」，用户按需开启。
        if selectedSourceID.isEmpty, let s = sources.screens.first {
            selectScreen(.screen(s.id))
        }
    }

    // MARK: - 源切换

    func selectScreen(_ source: SourceKind?) {
        selectedSourceID = source.map {
            switch $0 { case .screen(let id), .window(let id), .muxed(let id): return id
                        default: return "" }
        } ?? ""
        if case let .muxed(deviceID)? = source {
            // USB 复合设备走 AVFoundation 的 muxed 路径
            capturer.stop()
            isMuxedSource = true
            muxedDeviceID = deviceID
            muxedCapturer.select(deviceID: deviceID)
            return
        }
        isMuxedSource = false
        muxedDeviceID = nil
        muxedCapturer.select(deviceID: nil)
        guard let source else { capturer.stop(); return }
        capturer.start(source: source, captureAudio: captureSystemAudio, fps: frameRate) { [weak self] error in
            if let error { self?.onCaptureError?(error) }
        }
    }

    /// 当前所选视频源是否仍在扫描清单里（屏幕/窗口/复合设备/摄像头）。
    func isAnySelectedSourceAlive() -> Bool {
        if !selectedSourceID.isEmpty {
            let alive = sources.screens.contains { $0.id == selectedSourceID }
                || sources.windows.contains { $0.id == selectedSourceID }
                || sources.muxedDevices.contains { $0.id == selectedSourceID }
            if alive { return true }
        }
        if !selectedCameraID.isEmpty, AVCaptureDevice(uniqueID: selectedCameraID) != nil {
            return true
        }
        return false
    }

    /// 所选视频源失效（USB 设备拔出、窗口关闭等）时自动回退默认源；
    /// 录制中失效则先结束录制，再经回调通知 UI 弹提示。
    func validateSelectedSources() {
        var invalidScreen = false
        if !selectedSourceID.isEmpty {
            let alive = sources.screens.contains { $0.id == selectedSourceID }
                || sources.windows.contains { $0.id == selectedSourceID }
                || sources.muxedDevices.contains { $0.id == selectedSourceID }
            invalidScreen = !alive
        }
        let invalidCamera = !selectedCameraID.isEmpty
            && AVCaptureDevice(uniqueID: selectedCameraID) == nil
        guard invalidScreen || invalidCamera else { return }
        let wasRecording = isRecording
        if wasRecording { stopRecording() }
        if invalidCamera { selectCamera(nil) }
        if invalidScreen {
            if let def = sources.screens.first {
                selectScreen(.screen(def.id))
            } else {
                selectScreen(nil)
            }
        }
        DispatchQueue.main.async {
            self.onSourceInvalidated?(wasRecording)
            // 回退后立刻强制合成一帧：清除旧源的最后一帧残留（小窗停在最后一帧）。
            self.lastCompositeTime = 0
            self.renderTick()
        }
    }

    func selectCamera(_ id: String?) {
        let newId = id ?? ""
        if newId.isEmpty {
            // 不使用摄像头：播缩隐动画后停画。
            setPendingCameraSwitch(nil)
            selectedCameraID = newId
            pipAnimTarget = 0
            applyCameraInput(newId)
            return
        }
        if !selectedCameraID.isEmpty, selectedCameraID != newId, pipAnim > 0.01 {
            // 相机 A → 相机 B：先缩隐旧小窗（旧相机仍出帧，消失动画期间内容是实时的），
            // 收敛到 0 后由 renderTick 换源并放出现动画。
            setPendingCameraSwitch(newId)
            selectedCameraID = newId
            pipAnimTarget = 0
            return
        }
        // 关闭态开启 / 同相机：闸门等新相机首帧后播出现动画。
        setPendingCameraSwitch(nil)
        selectedCameraID = newId
        pipAnimTarget = 1
        openCameraGate()
        applyCameraInput(newId)
    }

    private func openCameraGate() {
        frameLock.lock()
        cameraGatePending = true
        cameraGateOpenAt = CACurrentMediaTime() + 0.4
        frameLock.unlock()
    }

    private func setPendingCameraSwitch(_ id: String?) {
        frameLock.lock()
        pendingCameraSwitch = id
        frameLock.unlock()
    }

    private func applyCameraInput(_ id: String) {
        frameLock.lock()
        _cameraInputID = nil
        frameLock.unlock()
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { _ in }
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            if let input = self.cameraInput {
                self.session.removeInput(input)
                self.cameraInput = nil
            }
            if let device = AVCaptureDevice(uniqueID: id),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input) {
                self.session.addInput(input)
                self.cameraInput = input
            }
            self.session.commitConfiguration()
            self.frameLock.lock()
            self._cameraInputID = self.cameraInput != nil ? id : nil
            self.frameLock.unlock()
            self.configureSessionIfNeededLocked()
            self.updateSessionRunningLocked()
        }
    }

    func selectMic(_ id: String?) {
        micInputID = id
        if id != nil {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    if !granted {
                        DispatchQueue.main.async {
                            self.onCaptureError?(NSError(domain: NSCocoaErrorDomain, code: 0, userInfo: [
                                NSLocalizedDescriptionKey: "麦克风权限未授权：请在「系统设置 → 隐私与安全性 → 麦克风」中允许本应用。"]))
                        }
                    }
                }
            case .denied, .restricted:
                onCaptureError?(NSError(domain: NSCocoaErrorDomain, code: 0, userInfo: [
                    NSLocalizedDescriptionKey: "麦克风权限被拒绝：请在「系统设置 → 隐私与安全性 → 麦克风」中允许本应用。"]))
            default:
                break
            }
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            if let input = self.micInput {
                self.session.removeInput(input)
                self.micInput = nil
            }
            if let id, let device = AVCaptureDevice(uniqueID: id),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input) {
                self.session.addInput(input)
                self.micInput = input
                self.micInputID = id
            }
            self.session.commitConfiguration()
            self.updateSessionRunningLocked()
        }
    }

    func setSystemAudioEnabled(_ enabled: Bool) {
        captureSystemAudio = enabled
        // 若当前已有屏幕源在采集，重启流以应用音频开关
        if let source = capturer.currentSource {
            capturer.start(source: source, captureAudio: enabled, fps: frameRate, completion: nil)
        }
    }

    // MARK: - 会话生命周期

    func startCaptureSessionIfNeeded() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureSessionIfNeededLocked()
            self.updateSessionRunningLocked()
        }
    }

    /// 仅在 sessionQueue 上调用：输出与输入一起存在，避免“只加了输入没有输出”导致回调永远不来。
    private func configureSessionIfNeededLocked() {
        guard !sessionConfigured else { return }
        session.beginConfiguration()
        // 摄像头清晰度用 .high：720p 在「摄像头全屏 / 4K 分屏」下要被拉伸 1.5~3 倍，卖点直接糊掉。
        session.sessionPreset = .high
        if session.canAddOutput(videoOutput) {
            videoOutput.alwaysDiscardsLateVideoFrames = true
            session.addOutput(videoOutput)
        }
        if session.canAddOutput(audioOutput) {
            session.addOutput(audioOutput)
        }
        session.commitConfiguration()
        sessionConfigured = true
    }

    private func updateSessionRunningLocked() {
        let wantsRunning = cameraInput != nil || micInput != nil
        if wantsRunning {
            if !session.isRunning { session.startRunning() }
        } else if session.isRunning {
            session.stopRunning()
        }
    }

    // MARK: - 渲染循环

    func startRendering() {
        guard renderTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / Double(max(1, frameRate)), repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.renderTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        renderTimer = timer
    }

    /// 重新按当前帧率设置渲染节奏（帧率变更时调用）。
    func updateRenderRate() {
        renderTimer?.invalidate()
        renderTimer = nil
        startRendering()
    }

    private func renderTick() {
        // 节流：设备预览回调会额外触发 renderTick，实际写入帧率不得高于设定帧率；
        // 录制 pts 一律按挂钟计算，保证文件播放速度恒为 1 倍。
        let now = CACurrentMediaTime()
        let interval = 1.0 / Double(max(1, frameRate))
        if now - lastCompositeTime < interval * 0.8 { return }
        lastCompositeTime = now
        lastFrameT = now
        let screen: CVPixelBuffer?
        if isMuxedSource {
            screen = muxedCapturer.currentPreview().0
        } else {
            screen = capturer.latestScreenFrame()
        }
        frameLock.lock()
        let camera = _cameraFrame
        frameLock.unlock()
        // 切换摄像头：旧小窗缩隐动画收敛到位后，才换源并放出现动画。
        var swapTo: String?
        frameLock.lock()
        if let pending = pendingCameraSwitch, pipAnim <= 0.01 {
            pendingCameraSwitch = nil
            cameraGatePending = true
            cameraGateOpenAt = CACurrentMediaTime() + 0.4
            pipAnimTarget = 1
            swapTo = pending
        } else if cameraGatePending, pipAnimTarget <= 0.5 {
            // 闸门等首帧期间小窗目标已关（如切到「不使用摄像头」）：清闸门，避免无帧可等。
            // 不做超时兜底：网络摄像头出帧再慢也等新帧到达才放小窗，宁可晚不可假。
            cameraGatePending = false
        }
        let gateBlocks = cameraGatePending
        frameLock.unlock()
        if let swapTo { applyCameraInput(swapTo) }
        // 动画进度向目标收敛（约 0.25s）；进度归零后彻底停画小窗，
        // 避免「不使用摄像头」后小窗停在最后一帧。
        // 闸门挡住（等新相机首帧）期间出现进度保持 0，闸门一开才从 0 开始放大，
        // 否则等待期进度已收敛到 1，小窗会「全尺寸直接出现」没有动画。
        let delta = pipAnimTarget - pipAnim
        if gateBlocks, pipAnimTarget > 0.5 {
            pipAnim = 0
        } else {
            pipAnim = abs(delta) < 0.01 ? pipAnimTarget : pipAnim + delta * 0.22
        }
        let visibleCamera = (camera != nil && !gateBlocks && pipAnim > 0.01) ? camera : nil
        guard screen != nil || visibleCamera != nil else { return }

        let (w, h) = recordingCanvas ?? outputSize()
        guard let out = compositor.composite(screen: screen, camera: visibleCamera,
                                             layout: layout, corner: corner,
                                             outWidth: w, outHeight: h,
                                             mirrorCamera: mirrorCamera,
                                             cameraScale: CGFloat(pipAnim)) else { return }

        CanvasView.shared?.enqueue(out.pixelBuffer)

        // 首帧到达后才 startWriting：避免产出无轨道的空文件。
        if isRecording && !isPaused {
            if !writerStarted, let r = recorder { r.start(); writerStarted = true }
            let pts = CMTimeMakeWithSeconds(max(0, now - recordStartT - pausedAccum), preferredTimescale: 600)
            recorder?.appendVideo(out.pixelBuffer, pts: pts)
        }

        if !didDeliverFirstFrame {
            didDeliverFirstFrame = true
            onFirstFrame?()
        }
    }

    func outputSize() -> (Int, Int) {
        if isMuxedSource {
            let size = muxedCapturer.currentPreview().1
            if size.width > 0 && size.height > 0 {
                return (Int(size.width) & ~1, Int(size.height) & ~1)
            }
        }
        let native = capturer.sourceSize
        let baseW: Int
        let baseH: Int
        if native.width > 0 && native.height > 0 {
            baseW = Int(native.width)
            baseH = Int(native.height)
        } else {
            baseW = 1920
            baseH = 1080
        }
        guard let targetH = resOption.height else {
            // 跟随源：限制最大边 2160，保持 16:9 近似
            let scale = min(1.0, 2160.0 / Double(max(baseW, baseH)))
            return (Int(Double(baseW) * scale) & ~1, Int(Double(baseH) * scale) & ~1)
        }
        let w = Int(Double(baseW) * Double(targetH) / Double(baseH)) & ~1
        return (max(w, 160), targetH & ~1)
    }

    // MARK: - 录制控制

    func startRecording(to finalURL: URL) throws {
        guard !isRecording else { return }
        let (w, h) = outputSize()
        recordingCanvas = (w, h)
        recordStartT = CACurrentMediaTime()
        lastCompositeTime = 0
        lastFrameT = 0
        writerStarted = false
        isPaused = false
        segmentIndex = 1
        lastStopIsFinal = true
        finalOutputURL = finalURL
        _ = try makeRecorder(tempURL: Self.tempURL())
        outputURL = currentTempURL
        isRecording = true
        pausedAccum = 0
        pauseStartT = 0
        sources.isRecording = true
        armSegmentTimer()
        onRecordingStateChanged?(true)
    }

    private func makeRecorder(tempURL: URL) throws -> Recorder {
        let (w, h) = recordingCanvas ?? outputSize()
        // USB muxed 源：合成画面 + 设备音频轨，与屏幕源一样经过合成器录制
        let r = try Recorder(outputURL: tempURL, width: w, height: h, fps: Int32(frameRate),
                             captureMic: micInput != nil, captureSystemAudio: captureSystemAudio,
                             captureMuxedAudio: isMuxedSource, codec: OutputSettingStore.codec)
        recorder = r
        currentTempURL = tempURL
        return r
    }

    private static func tempURL() -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("DualRecorder-raw-\(f.string(from: Date()))-\(UUID().uuidString.prefix(4)).mov")
    }

    func stopRecording() {
        guard isRecording, recorder != nil, outputURL != nil else { return }
        isRecording = false
        isPaused = false
        segmentTimer?.invalidate()
        segmentTimer = nil
        sources.isRecording = false
        recordingCanvas = nil
        closeSegment(isFinal: true)
        onRecordingStateChanged?(false)
        onPausedChanged?(false)
    }

    /// 暂停/继续：真冻结——暂停期间不写帧也不写音频、不收尾分段不导出；
    /// pts 按挂钟计算，暂停区间在成片时间轴里自然跳过。
    func togglePause() {
        guard isRecording else { return }
        isPaused.toggle()
        recorder?.isPaused = isPaused
        if isPaused {
            pauseStartT = CACurrentMediaTime()
            segmentTimer?.invalidate()
            segmentTimer = nil
        } else {
            pausedAccum += CACurrentMediaTime() - pauseStartT
            lastCompositeTime = 0
            armSegmentTimer()
        }
        onPausedChanged?(isPaused)
    }

    private func armSegmentTimer() {
        segmentTimer?.invalidate()
        segmentTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.rotateSegment() }
        }
    }

    /// 每 30 分钟自动分段，长课时段不怕崩。
    private func rotateSegment() {
        guard isRecording, !isPaused else { return }
        closeSegment(isFinal: false)
        openNextSegment()
    }

    private func closeSegment(isFinal: Bool) {
        guard let r = recorder, let url = outputURL else { return }
        recorder = nil
        lastStopIsFinal = isFinal
        r.finish { [weak self] error in
            self?.onRecorderFinished?(url, error)
        }
    }

    private func openNextSegment() {
        guard isRecording, let final = finalOutputURL else { return }
        segmentIndex += 1
        let stem = final.deletingPathExtension().lastPathComponent
        let next = final.deletingLastPathComponent()
            .appendingPathComponent("\(stem)-\(segmentIndex).\(final.pathExtension)")
        finalOutputURL = next
        // 新分段重置时间轴：视频 pts 与音频都从 0 起。
        // 不重置则第 2 段视频 pts 带着全录程的 ~1800s，与音频错开一整段。
        recordStartT = CACurrentMediaTime()
        pausedAccum = 0
        lastCompositeTime = 0
        do {
            _ = try makeRecorder(tempURL: Self.tempURL())
            outputURL = currentTempURL
            writerStarted = false
        } catch {
            onCaptureError?(error)
        }
    }

    /// 录前自检：返回（阻断原因，非阻断警告）。
    func preflight() -> (block: [String], warn: String?) {
        var block: [String] = []
        var warn: String? = nil
        if selectedSourceID.isEmpty && selectedCameraID.isEmpty {
            block.append("还没选输入源：在「输入源」菜单里选一个屏幕或窗口。")
        } else if lastFrameT == 0 {
            block.append("输入源还没有第一帧画面，请稍等片刻再试。")
        } else if CACurrentMediaTime() - lastFrameT > 3 {
            block.append("输入源已经 3 秒没有新画面，可能已断开或未授权。")
        }
        if let values = try? FileManager.default.attributesOfFileSystem(forPath: ExportPath.directory.path),
           let free = (values[.systemFreeSize] as? NSNumber)?.int64Value {
            let (w, h) = outputSize()
            let bytesPerHour = max(6_000_000.0, Double(w * h) * 4) / 8 * 3600
            let minutes = Double(free) / bytesPerHour * 60
            if minutes < 20 {
                block.append("硬盘空间只够按当前设置再录约 \(Int(minutes)) 分钟，建议切 1080p 或清理磁盘。")
            }
        }
        if micInputID != nil, lastMicLevelT > 0, CACurrentMediaTime() - lastMicLevelT > 5 {
            warn = "麦克风似乎没有采集到声音。"
        }
        return (block, warn)
    }

    /// 退出兜底：同步写完进行中的文件，避免进程先死留下打不开的 mov。
    func syncFinishRecordingIfActive() {
        guard let r = recorder, !r.isFinished else { return }
        r.syncFinish()
    }
}

// MARK: - 采集回调

extension Engine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput, let pb = sampleBuffer.imageBuffer {
            Task { @MainActor [weak self] in self?.setCameraFrame(pb) }
        } else if output === audioOutput {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.recorder?.appendMicAudio(sampleBuffer)
                // 麦克风电平（每 3 个缓冲采样一次）：底栏电平表用
                self.micLevelCount += 1
                if self.micLevelCount % 3 == 0, let data = AudioMixdown.readFloat(sampleBuffer) {
                    var sum = 0.0
                    var n = 0
                    var i = 0
                    while i < data.count {
                        sum += Double(data[i]) * Double(data[i])
                        n += 1
                        i += 4
                    }
                    let rms = n > 0 ? (sum / Double(n)).squareRoot() : 0
                    self.lastMicLevelT = CACurrentMediaTime()
                    self.onMicLevel?(Float(min(1.0, rms * 6)))
                }
            }
        }
    }
}
