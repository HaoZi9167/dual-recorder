import AppKit
import AVFoundation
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
    var captureSystemAudio = false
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

    var onSourcesChanged: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    var onRecordingStateChanged: ((Bool) -> Void)?
    var onRecorderFinished: ((URL, Error?) -> Void)?
    var onCaptureError: ((Error) -> Void)?

    override init() {
        super.init()
        sources.onSourcesChanged = { [weak self] in self?.onSourcesChanged?() }
        capturer.onScreenFrame = { [weak self] pb in self?.setScreenFrame(pb) }
        capturer.onSystemAudio = { [weak self] sb in self?.recorder?.appendSystemAudio(sb) }
        capturer.onStreamError = { [weak self] err in self?.onCaptureError?(err) }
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
        _cameraFrame = pb
        frameLock.unlock()
    }

    // MARK: - 源切换

    func selectScreen(_ source: SourceKind?) {
        selectedSourceID = source.map {
            switch $0 { case .screen(let id), .window(let id), .muxed(let id): return id
                        default: return "" }
        } ?? ""
        if case let .muxed(deviceID)? = source {
            // USB 复合设备走 AVFoundation 的 muxed 路径（QuickRecorder 同路径）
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

    func selectCamera(_ id: String?) {
        selectedCameraID = id ?? ""
        frameLock.lock()
        _cameraFrame = nil
        _cameraInputID = nil
        frameLock.unlock()
        if let id, AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { _ in }
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            if let input = self.cameraInput {
                self.session.removeInput(input)
                self.cameraInput = nil
            }
            if let id, let device = AVCaptureDevice(uniqueID: id),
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
        session.sessionPreset = .hd1280x720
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
        let screen: CVPixelBuffer?
        if isMuxedSource {
            screen = muxedCapturer.currentPreview().0
        } else {
            screen = capturer.latestScreenFrame()
        }
        frameLock.lock()
        let camera = _cameraFrame
        frameLock.unlock()
        guard screen != nil || camera != nil else { return }

        let (w, h) = recordingCanvas ?? outputSize()
        guard let out = compositor.composite(screen: screen, camera: camera,
                                             layout: layout, corner: corner,
                                             outWidth: w, outHeight: h,
                                             mirrorCamera: mirrorCamera) else { return }

        CanvasView.shared?.enqueue(out.pixelBuffer)

        if isRecording {
            let pts = CMTimeMakeWithSeconds(max(0, now - recordStartT), preferredTimescale: 600)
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

    func startRecording(to url: URL) throws {
        guard !isRecording else { return }
        let (w, h) = outputSize()
        recordingCanvas = (w, h)
        recordStartT = CACurrentMediaTime()
        lastCompositeTime = 0
        // USB muxed 源：合成画面 + 设备音频轨，与屏幕源一样经过合成器录制
        let captureMuxedAudio = isMuxedSource
        let r = try Recorder(outputURL: url, width: w, height: h, fps: Int32(frameRate),
                             captureMic: micInput != nil, captureSystemAudio: captureSystemAudio,
                             captureMuxedAudio: captureMuxedAudio)
        recorder = r
        outputURL = url
        r.start()
        isRecording = true
        sources.isRecording = true
        onRecordingStateChanged?(true)
    }

    func stopRecording() {
        guard isRecording, let r = recorder, let url = outputURL else { return }
        isRecording = false
        sources.isRecording = false
        recordingCanvas = nil
        onRecordingStateChanged?(false)
        r.finish { [weak self] error in
            self?.onRecorderFinished?(url, error)
        }
    }
}

// MARK: - 采集回调

extension Engine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput, let pb = sampleBuffer.imageBuffer {
            Task { @MainActor [weak self] in self?.setCameraFrame(pb) }
        } else if output === audioOutput {
            Task { @MainActor [weak self] in self?.recorder?.appendMicAudio(sampleBuffer) }
        }
    }
}
