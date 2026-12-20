import AVFoundation
import CoreMedia
import CoreVideo

/// 把合成帧 + 麦克风/系统音频写成 .mov（H.264 + AAC）
final class Recorder {
    private let writer: AVAssetWriter
    private var videoInput: AVAssetWriterInput?
    private var micInput: AVAssetWriterInput?
    private var sysInput: AVAssetWriterInput?
    private var muxedAudioInput: AVAssetWriterInput?
    private let queue = DispatchQueue(label: "dualrecorder.writer")
    private var frameIndex: Int64 = 0
    private let fps: Int32
    private var audioStart: CMTime = .invalid
    private var started = false
    private(set) var isFinished = false

    enum RecorderError: Error, LocalizedError {
        case cannotCreate(String)
        var errorDescription: String? {
            switch self {
            case .cannotCreate(let m): return "无法创建录制文件: \(m)"
            }
        }
    }

    init(outputURL: URL, width: Int, height: Int, fps: Int32,
         captureMic: Bool, captureSystemAudio: Bool, captureMuxedAudio: Bool = false) throws {
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
        self.fps = max(1, fps)
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            // QuickRecorder 写法：颜色三元组必须整体放在 AVVideoColorPropertiesKey 字典内，
            // 而不是平铺在 outputSettings 顶层（顶层写法会被忽略，导致偏色）。
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ] as [String: Any],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(6_000_000, Int(Double(width * height) * 4)),
                AVVideoMaxKeyFrameIntervalKey: 90,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        if writer.canAdd(video) { writer.add(video); videoInput = video }

        if captureMic {
            let mic = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 48000,
            ])
            mic.expectsMediaDataInRealTime = true
            if writer.canAdd(mic) { writer.add(mic); micInput = mic }
        }

        if captureSystemAudio {
            let sys = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48000,
            ])
            sys.expectsMediaDataInRealTime = true
            if writer.canAdd(sys) { writer.add(sys); sysInput = sys }
        }

        if captureMuxedAudio {
            let mux = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48000,
            ])
            mux.expectsMediaDataInRealTime = true
            if writer.canAdd(mux) { writer.add(mux); muxedAudioInput = mux }
        }
    }

    func start() {
        queue.async {
            self.started = self.writer.startWriting()
            if self.started {
                self.writer.startSession(atSourceTime: .zero)
            }
        }
    }

    // MARK: - 视频帧

    func appendVideo(_ pixelBuffer: CVPixelBuffer) {
        queue.async { [weak self] in
            guard let self, self.started, !self.isFinished,
                  let input = self.videoInput, input.isReadyForMoreMediaData else { return }
            let pts = CMTime(value: self.frameIndex, timescale: CMTimeScale(self.fps))
            self.frameIndex += 1
            if let sb = Self.makeVideoSampleBuffer(from: pixelBuffer, pts: pts, fps: Int(self.fps)) {
                input.append(sb)
            }
        }
    }

    private static func makeVideoSampleBuffer(from pixelBuffer: CVPixelBuffer, pts: CMTime, fps: Int) -> CMSampleBuffer? {
        var formatDesc: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc) == noErr,
            let fmt = formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, fps))),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt,
            sampleTiming: &timing, sampleBufferOut: &sb)
        guard status == noErr else { return nil }
        return sb
    }

    // MARK: - 音频（时间戳平移到会话起点）

    func appendMicAudio(_ sampleBuffer: CMSampleBuffer) {
        enqueueAudio(sampleBuffer, to: \.micInput)
    }

    func appendSystemAudio(_ sampleBuffer: CMSampleBuffer) {
        enqueueAudio(sampleBuffer, to: \.sysInput)
    }

    func appendMuxedAudio(_ sampleBuffer: CMSampleBuffer) {
        enqueueAudio(sampleBuffer, to: \.muxedAudioInput)
    }

    private func enqueueAudio(_ sampleBuffer: CMSampleBuffer, to keyPath: KeyPath<Recorder, AVAssetWriterInput?>) {
        queue.async { [weak self] in
            guard let self, self.started, !self.isFinished,
                  let input = self[keyPath: keyPath], input.isReadyForMoreMediaData else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if self.audioStart == .invalid {
                self.audioStart = pts
            }
            let shifted = CMTimeSubtract(pts, self.audioStart)
            var timing = CMSampleTimingInfo(
                duration: CMSampleBufferGetDuration(sampleBuffer),
                presentationTimeStamp: shifted,
                decodeTimeStamp: .invalid)
            var newSB: CMSampleBuffer?
            let st = CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleBufferOut: &newSB)
            if st == noErr, let newSB {
                input.append(newSB)
            }
        }
    }

    // MARK: - 结束

    func finish(completion: ((Error?) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { completion?(nil); return }
            guard !self.isFinished else { completion?(nil); return }
            self.isFinished = true
            self.videoInput?.markAsFinished()
            self.micInput?.markAsFinished()
            self.sysInput?.markAsFinished()
            self.muxedAudioInput?.markAsFinished()
            self.writer.finishWriting {
                DispatchQueue.main.async { completion?(self.writer.error) }
            }
        }
    }
}
