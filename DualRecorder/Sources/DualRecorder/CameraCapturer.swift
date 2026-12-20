import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

/// 独立的摄像头采集器（类似 OBS 的“视频采集设备”源）：
/// 只负责从一个 AVCaptureDevice 取视频帧，把最新帧交给合成器叠加在屏幕之上，
/// 不依赖屏幕采集，也不依赖大杂烩式的 misc 会话。
final class CameraCapturer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let sessionQueue = DispatchQueue(label: "dualrecorder.camera.session")
    private let videoQueue = DispatchQueue(label: "dualrecorder.camera.frames")

    private var session: AVCaptureSession?
    private var input: AVCaptureDeviceInput?
    private var output: AVCaptureVideoDataOutput?
    private var currentDeviceID: String?

    private let frameLock = NSLock()
    private var latestBuffer: CVPixelBuffer?
    private var latestSize: CGSize = .zero
    private var frameCount = 0

    /// 每收到一帧回调（在采集队列上调用）
    var onFrame: ((CVPixelBuffer) -> Void)?
    /// 会话无法启动/输入无效时回调错误描述
    var onError: ((String) -> Void)?

    var isRunning: Bool {
        sessionQueue.sync { session?.isRunning ?? false }
    }

    func currentFrame() -> (CVPixelBuffer?, CGSize) {
        frameLock.lock()
        defer { frameLock.unlock() }
        return (latestBuffer, latestSize)
    }

    private func setFrame(_ pb: CVPixelBuffer?) {
        frameLock.lock()
        latestBuffer = pb
        if let pb {
            latestSize = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
        } else {
            latestSize = .zero
        }
        frameLock.unlock()
    }

    /// 启动摄像头采集。先清掉旧会话，再异步构建新会话并 startRunning。
    func start(deviceID: String) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stopQueueLocked()
            guard let device = AVCaptureDevice(uniqueID: deviceID) else {
                self.onError?("找不到摄像头设备：\(deviceID)")
                return
            }
            guard let input = try? AVCaptureDeviceInput(device: device),
                  self.configure(device: device, input: input) else {
                self.onError?("无法接入摄像头：\(device.localizedName)")
                return
            }
            self.currentDeviceID = deviceID
            self.session?.startRunning()
        }
    }

    private func configure(device: AVCaptureDevice, input: AVCaptureDeviceInput) -> Bool {
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .high
        guard session.canAddInput(input) else { return false }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        output.setSampleBufferDelegate(self, queue: videoQueue)
        guard session.canAddOutput(output) else { return false }
        session.addOutput(output)
        // 摄像头原始方向（前置摄像头的镜像由系统处理）
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.isVideoMirrored = false
        }
        session.commitConfiguration()
        self.session = session
        self.input = input
        self.output = output
        return true
    }

    func stop() {
        sessionQueue.async { [weak self] in
            self?.stopQueueLocked()
        }
    }

    private func stopQueueLocked() {
        if let session, session.isRunning { session.stopRunning() }
        output?.setSampleBufferDelegate(nil, queue: nil)
        session = nil
        input = nil
        output = nil
        currentDeviceID = nil
        setFrame(nil)
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === self.output, let pb = sampleBuffer.imageBuffer else { return }
        setFrame(pb)
        frameLock.lock()
        frameCount += 1
        let n = frameCount
        frameLock.unlock()
        if n % 90 == 1 {
            NSLog("DualRecorder: camera frames=%d size=%dx%d", n,
                  CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
        }
        onFrame?(pb)
    }
}
