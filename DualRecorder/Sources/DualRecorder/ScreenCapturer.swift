import Foundation
import ScreenCaptureKit
import AVFoundation

/// 线程安全的最新帧缓存（供 nonisolated 采集回调写入）
final class FrameCache: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    func set(_ pb: CVPixelBuffer?) {
        lock.lock(); buffer = pb; lock.unlock()
    }
    func get() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }; return buffer
    }
}

@MainActor
final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private(set) var currentSource: SourceKind?

    /// 最新一帧屏幕画面（线程安全读取）
    let frameCache = FrameCache()
    private(set) var sourceSize: CGSize = .zero

    var onScreenFrame: ((CVPixelBuffer) -> Void)?
    var onSystemAudio: ((CMSampleBuffer) -> Void)?
    var onStreamError: ((Error) -> Void)?

    var isCapturing: Bool { stream != nil }

    func start(source: SourceKind, captureAudio: Bool, fps: Int = 30, completion: ((Error?) -> Void)? = nil) {
        stop()
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let filter: SCContentFilter
                switch source {
                case let .screen(idStr):
                    guard let id = UInt32(idStr),
                          let display = content.displays.first(where: { $0.displayID == id }) else {
                        throw NSError(domain: "DualRecorder", code: -1,
                                      userInfo: [NSLocalizedDescriptionKey: "找不到指定的屏幕"])
                    }
                    filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
                case let .window(idStr):
                    guard let id = UInt32(idStr),
                          let window = content.windows.first(where: { $0.windowID == id }) else {
                        throw NSError(domain: "DualRecorder", code: -2,
                                  userInfo: [NSLocalizedDescriptionKey: "找不到指定的窗口"])
                    }
                    filter = SCContentFilter(desktopIndependentWindow: window)
                default:
                    throw NSError(domain: "DualRecorder", code: -3,
                                  userInfo: [NSLocalizedDescriptionKey: "不支持的屏幕源类型"])
                }

                let config = SCStreamConfiguration()
                // QuickRecorder 的做法：用 contentRect（点）× filter.pointPixelScale（点→像素），
                // 显式请求 Retina 原生像素尺寸。不能把 contentRect 直接当像素，也不能只依赖默认值。
                let scale = Int(filter.pointPixelScale)
                config.width = max(1, Int(filter.contentRect.width) * max(1, scale))
                config.height = max(1, Int(filter.contentRect.height) * max(1, scale))
                config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
                config.queueDepth = 3
                config.showsCursor = true
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.colorSpaceName = CGColorSpace.sRGB
                if captureAudio {
                    config.capturesAudio = true
                    config.sampleRate = 48000
                    config.channelCount = 2
                }

                let s = SCStream(filter: filter, configuration: config, delegate: self)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
                if captureAudio {
                    try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: .main)
                }
                try await s.startCapture()
                self.stream = s
                self.currentSource = source
                self.frameCache.set(nil)
                DispatchQueue.main.async { completion?(nil) }
            } catch {
                DispatchQueue.main.async { completion?(error) }
            }
        }
    }

    func stop() {
        guard let s = stream else { return }
        stream = nil
        currentSource = nil
        frameCache.set(nil)
        Task { try? await s.stopCapture() }
    }

    func latestScreenFrame() -> CVPixelBuffer? {
        frameCache.get()
    }

    // MARK: - SCStreamOutput

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard let pb = sampleBuffer.imageBuffer else { return }
            frameCache.set(pb)
            MainActor.assumeIsolated {
                if self.sourceSize.width <= 0 || self.sourceSize.height <= 0 {
                    self.sourceSize = CGSize(width: CVPixelBufferGetWidth(pb),
                                             height: CVPixelBufferGetHeight(pb))
                }
                self.onScreenFrame?(pb)
            }
        case .audio:
            MainActor.assumeIsolated {
                self.onSystemAudio?(sampleBuffer)
            }
        @unknown default:
            break
        }
    }

    // MARK: - SCStreamDelegate

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        // SCStreamDelegate 回调走 ScreenCaptureKit 内部状态队列（非 main），
        // 不能 assumeIsolated（会 dispatch_assert_queue 陷阱崩溃），跳回主线程。
        DispatchQueue.main.async {
            self.onStreamError?(error)
        }
    }
}
