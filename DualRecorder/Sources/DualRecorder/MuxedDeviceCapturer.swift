import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

/// USB iOS 设备采集（AVFoundation muxed 设备，QuickRecorder 同设备路径）：
/// 用一个 AVCaptureSession 同时输出视频帧（给合成器预览/录制）和音频帧（给 Recorder）。
/// 画面统一走引擎合成器，因此画中画、镜像、拖动、缩放对 USB 源同样生效。
final class MuxedDeviceCapturer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let lock = NSLock()
    private var session: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var deviceUniqueID: String?

    private(set) var latestPreviewBuffer: CVPixelBuffer?
    private(set) var previewSize: CGSize = .zero
    private(set) var isRecording = false
    private(set) var recordingURL: URL?
    private var finishCompletion: ((Error?) -> Void)?
    private var startWaiter: ((Error?) -> Void)?
    private let sessionQueue = DispatchQueue(label: "dualrecorder.muxed.session")
    private let videoQueue = DispatchQueue(label: "dualrecorder.muxed.preview")

    var onPreviewChanged: (() -> Void)?
    /// 音频帧回调（在采集队列上调用；由 Engine 转交 Recorder）
    var onAudio: ((CMSampleBuffer) -> Void)?

    private func setPreview(_ pb: CVPixelBuffer?) {
        lock.lock()
        latestPreviewBuffer = pb
        if let pb {
            previewSize = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
        } else {
            previewSize = .zero
        }
        lock.unlock()
    }

    func currentPreview() -> (CVPixelBuffer?, CGSize) {
        lock.lock()
        defer { lock.unlock() }
        return (latestPreviewBuffer, previewSize)
    }

    /// 选择或清除 USB 复合设备源。传入设备 uniqueID；nil 停止全部会话。
    func select(deviceID: String?) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stopSessionsLocked()
            self.deviceUniqueID = deviceID
            guard let deviceID, let device = AVCaptureDevice(uniqueID: deviceID),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                self.setPreview(nil)
                return
            }

            // 一个会话同时取视频帧与音频帧
            let session = AVCaptureSession()
            session.beginConfiguration()
            session.sessionPreset = .high
            if session.canAddInput(input) { session.addInput(input) }
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ]
            output.setSampleBufferDelegate(self, queue: self.videoQueue)
            if session.canAddOutput(output) { session.addOutput(output) }
            let audio = AVCaptureAudioDataOutput()
            audio.setSampleBufferDelegate(self, queue: self.videoQueue)
            if session.canAddOutput(audio) { session.addOutput(audio) }
            session.commitConfiguration()
            self.session = session
            self.videoOutput = output
            self.audioOutput = audio
            session.startRunning()
        }
    }

    /// 开始录制 muxed 设备到指定 URL；调用前必须先 select(deviceID:)。返回启动是否成功。
    func startRecording(to url: URL, mute: Bool = false) throws {
        _ = (url, mute)
        // USB 源也通过引擎合成器录制：本类只负责采集帧。
    }

    private func stopSessionsLocked() {
        if let s = session, s.isRunning { s.stopRunning() }
        session = nil
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        videoOutput = nil
        audioOutput?.setSampleBufferDelegate(nil, queue: nil)
        audioOutput = nil
        setPreview(nil)
        isRecording = false
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput, let pb = sampleBuffer.imageBuffer {
            setPreview(pb)
            onPreviewChanged?()
        } else if output === audioOutput {
            onAudio?(sampleBuffer)
        }
    }

}
