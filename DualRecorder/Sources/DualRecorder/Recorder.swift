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
         captureMic: Bool, captureSystemAudio: Bool, captureMuxedAudio: Bool = false,
         codec: VideoCodec = .h265) throws {
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
        self.fps = max(1, fps)
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: codec == .h265
                ? max(4_000_000, Int(Double(width * height) * 2.5))
                : max(6_000_000, Int(Double(width * height) * 4)),
            AVVideoMaxKeyFrameIntervalKey: 90,
        ]
        if codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec == .h265 ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            // QuickRecorder 写法：颜色三元组必须整体放在 AVVideoColorPropertiesKey 字典内，
            // 而不是平铺在 outputSettings 顶层（顶层写法会被忽略，导致偏色）。
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ] as [String: Any],
            AVVideoCompressionPropertiesKey: compression,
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

    /// pts 由调用方按挂钟给出（渲染循环实际速率可能高于设定帧率，
    /// 若按帧序号计数会把整段视频按比例慢放）。
    func appendVideo(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        queue.async { [weak self] in
            guard let self, self.started, !self.isFinished,
                  let input = self.videoInput, input.isReadyForMoreMediaData else { return }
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

    /// 真暂停：暂停期间音频帧不写入（视频由渲染循环上游门控）。
    var isPaused = false
    /// 暂停累计（秒）：音频 pts 同步扣除，与视频拼接语义一致。
    var pauseShift: Double = 0

    func appendMuxedAudio(_ sampleBuffer: CMSampleBuffer) {
        enqueueAudio(sampleBuffer, to: \.muxedAudioInput)
    }

    private func enqueueAudio(_ sampleBuffer: CMSampleBuffer, to keyPath: KeyPath<Recorder, AVAssetWriterInput?>) {
        guard !isPaused else { return }
        queue.async { [weak self] in
            guard let self, self.started, !self.isFinished,
                  let input = self[keyPath: keyPath], input.isReadyForMoreMediaData else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if self.audioStart == .invalid {
                self.audioStart = pts
            }
            var shifted = CMTimeSubtract(pts, self.audioStart)
            if self.pauseShift > 0 {
                shifted = CMTimeSubtract(shifted, CMTime(value: Int64(self.pauseShift * 1_000_000), timescale: 1_000_000))
            }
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
        // 必须强引用：调用方（closeSegment）已经把 recorder 置 nil，
        // 弱引用会让队列块拿到 nil，finishWriting 永远不执行，文件缺 moov 头报废。
        queue.async { [self] in
            guard !self.isFinished else { completion?(nil); return }
            // 首帧都没到就停止：writer 从未 startWriting，直接收尾不产出坏文件。
            guard self.writer.status == .writing else {
                self.isFinished = true
                completion?(nil)
                return
            }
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

    /// 退出兜底：同步走完 finishWriting（applicationWillTerminate 里用）。
    func syncFinish(timeout: Double = 20) {
        guard !isFinished else { return }
        let sem = DispatchSemaphore(value: 0)
        queue.async {
            guard !self.isFinished else { sem.signal(); return }
            self.isFinished = true
            self.videoInput?.markAsFinished()
            self.micInput?.markAsFinished()
            self.sysInput?.markAsFinished()
            self.muxedAudioInput?.markAsFinished()
            if self.writer.status == .writing {
                self.writer.finishWriting { sem.signal() }
            } else {
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + timeout)
    }
}
