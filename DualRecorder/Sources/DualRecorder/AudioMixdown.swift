import AVFoundation
import CoreMedia

/// 录完后离线混音，产出单个可直接播放的 .mp4。
///
/// 两步走：
/// 1. 音频：把独立音轨（麦克风 / 系统声）解码成 48kHz 立体声 float PCM，
///    按 pts 窗口对齐叠成一条音轨，编码 AAC 写临时 .m4a。
///    为什么不在实时链路里混：麦克风走 AVCapture 时钟、系统声走 ScreenCaptureKit
///    时钟，两个时钟源缓慢漂移，长录音后实时相加会周期性咔哒/相位抵消；
///    离线按 pts 对齐天然消解漂移，录制链路因此完全不用碰。
/// 2. 封装：AVMutableComposition 取原始录像的视频轨 + 上一步的混音轨，
///    AVAssetExportSession passthrough 重封装成 .mp4（视频不重编码）。
///
/// 增益：1 声道（麦克风）0dB，其余（系统声/设备声）-8dB；单窗峰值超过 0.99 时
/// 整窗按比例衰减防削顶。没有音轨时只封装视频。
enum AudioMixdown {
    enum MixError: Error, LocalizedError {
        case cannotRead(String)
        var errorDescription: String? {
            switch self { case .cannotRead(let m): return m }
        }
    }

    private static let targetRate = 48000.0
    private static let windowSeconds = 1.0

    /// 异步混音；completion 在主线程回调。
    static func mix(source: URL, destination: URL,
                    progress: ((Double) -> Void)? = nil,
                    completion: @escaping (Error?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let error = doMix(source: source, destination: destination, progress: progress)
            DispatchQueue.main.async { completion(error) }
        }
    }

    private struct Channel {
        let out: AVAssetReaderTrackOutput
        let gain: Float
        var done = false
        /// 尚未落到输出缓冲的交错采样。
        var pending: [Float] = []
        /// pending 首采样对应的输出时间（秒，相对全轨共同原点）。
        var pendingStart: Double = 0
    }

    private static func doMix(source: URL, destination: URL,
                              progress: ((Double) -> Void)?) -> Error? {
        let asset = AVURLAsset(url: source)
        let audioTracks = asset.tracks(withMediaType: .audio)
        let videoTracks = asset.tracks(withMediaType: .video)
        guard !audioTracks.isEmpty || !videoTracks.isEmpty else {
            return MixError.cannotRead("源文件没有轨道")
        }

        let dir = destination.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = UUID().uuidString.prefix(6)
        let tmpAudio = dir.appendingPathComponent(".mixing-audio-\(stamp).m4a")
        let tmpDest = dir.appendingPathComponent(".mixing-\(stamp).mp4")
        defer { try? FileManager.default.removeItem(at: tmpAudio) }

        // ── 第 1 步：混音 → 临时 .m4a（无音轨则跳过） ──
        var mixedAudio: URL?
        if !audioTracks.isEmpty {
            let reader: AVAssetReader
            do { reader = try AVAssetReader(asset: asset) } catch { return error }
            var chans: [Channel] = []
            var origins: [Double] = []
            for t in audioTracks {
                let o = AVAssetReaderTrackOutput(track: t, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsNonInterleaved: false,
                    AVSampleRateKey: Int(targetRate),
                    AVNumberOfChannelsKey: 2,
                ])
            guard reader.canAdd(o) else { continue }
            reader.add(o)
            var gain: Float = 0.4
            // 音频轨的 formatDescriptions 必为 CMFormatDescription；
            // 条件 downcast 到 CF 类型编译器判定恒成功，保持原强制转换。
            if let fmt = t.formatDescriptions.first as! CMFormatDescription?,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) {
                gain = asbd.pointee.mChannelsPerFrame == 1 ? 1.0 : 0.4
            }
            chans.append(Channel(out: o, gain: gain))
            origins.append(max(0, CMTimeGetSeconds(t.timeRange.start)))
            }
            guard !chans.isEmpty else { return MixError.cannotRead("没有可用的音频轨") }
            let origin = origins.min() ?? 0

            let writer: AVAssetWriter
            do { writer = try AVAssetWriter(url: tmpAudio, fileType: .mp4) } catch { return error }
            let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: Int(targetRate),
            ])
            guard writer.canAdd(audioIn) else { return MixError.cannotRead("无法编码混音轨") }
            writer.add(audioIn)
            guard writer.startWriting() else {
                return MixError.cannotRead(writer.error?.localizedDescription ?? "无法创建混音文件")
            }
            writer.startSession(atSourceTime: .zero)
            guard reader.startReading() else {
                return reader.error ?? MixError.cannotRead("读取源文件失败")
            }

            let total = max(0.1, CMTimeGetSeconds(asset.duration))
            let winFrames = Int(targetRate * windowSeconds)
            var cursor = 0.0
            var allDone = false
            while !allDone {
                var mix = [Float](repeating: 0, count: winFrames * 2)
                let winStartFrame = Int(round(cursor * targetRate))
                let winEndFrame = winStartFrame + winFrames
                for i in chans.indices {
                    guard !chans[i].done else { continue }
                    while true {
                        if chans[i].pending.isEmpty {
                            // 取下一块非空采样，按其 pts 定输出起点。
                            var got = false
                            while !got {
                                guard let sb = chans[i].out.copyNextSampleBuffer() else {
                                    chans[i].done = true; break
                                }
                                guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
                                let len = CMBlockBufferGetDataLength(block)
                                guard len > 0, len % MemoryLayout<Float>.size == 0 else { continue }
                                var bytes = [UInt8](repeating: 0, count: len)
                                let ok = bytes.withUnsafeMutableBufferPointer { ptr -> Bool in
                                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len,
                                                               destination: ptr.baseAddress!) == noErr
                                }
                                guard ok else { continue }
                                let floats = bytes.withUnsafeBufferPointer { buf in
                                    UnsafeBufferPointer<Float>(
                                        start: UnsafeRawPointer(buf.baseAddress!).assumingMemoryBound(to: Float.self),
                                        count: len / MemoryLayout<Float>.size)
                                }
                                guard floats.count >= 2 else { continue }
                                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                                guard pts.isFinite, pts >= origin else { continue }
                                chans[i].pending = Array(floats)
                                chans[i].pendingStart = pts - origin
                                got = true
                            }
                            if chans[i].done { break }
                        }
                        let startFrame = Int(round(chans[i].pendingStart * targetRate))
                        if startFrame >= winEndFrame { break }
                        let availFrames = min(chans[i].pending.count / 2, winEndFrame - startFrame)
                        let dst = (startFrame - winStartFrame) * 2
                        let gain = chans[i].gain
                        for k in 0..<(availFrames * 2) { mix[dst + k] += chans[i].pending[k] * gain }
                        chans[i].pending.removeFirst(availFrames * 2)
                        chans[i].pendingStart += Double(availFrames) / targetRate
                    }
                }
                allDone = chans.allSatisfy { $0.done && $0.pending.isEmpty }
                var winMax: Float = 0
                for v in mix { winMax = max(winMax, abs(v)) }
                if winMax > 0.99 {
                    let k = 0.99 / winMax
                    for i in 0..<mix.count { mix[i] *= k }
                }
                if let sb = Self.makeAudioSampleBuffer(interleaved: mix, ptsSeconds: cursor,
                                                       durationSeconds: windowSeconds) {
                    while !audioIn.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
                    audioIn.append(sb)
                }
                cursor += windowSeconds
                progress?(min(1, cursor / total))
            }
            audioIn.markAsFinished()
            let finished = DispatchSemaphore(value: 0)
            writer.finishWriting { finished.signal() }
            finished.wait()
            guard writer.status == .completed else {
                return writer.error ?? MixError.cannotRead("写混音文件失败")
            }
            mixedAudio = tmpAudio
        }

        // ── 第 2 步：composition + passthrough 导出成 .mp4（视频不重编码） ──
        let comp = AVMutableComposition()
        let range = CMTimeRangeMake(start: .zero, duration: asset.duration)
        if let vt = videoTracks.first,
           let vComp = comp.addMutableTrack(withMediaType: .video,
                                            preferredTrackID: kCMPersistentTrackID_Invalid) {
            do { try vComp.insertTimeRange(range, of: vt, at: .zero) }
            catch { return MixError.cannotRead("合成视频轨失败：\(error.localizedDescription)") }
        }
        if let mixedAudio,
           let aComp = comp.addMutableTrack(withMediaType: .audio,
                                            preferredTrackID: kCMPersistentTrackID_Invalid) {
            do {
                let mixedAsset = AVURLAsset(url: mixedAudio)
                guard let at = mixedAsset.tracks(withMediaType: .audio).first else {
                    return MixError.cannotRead("混音轨缺失")
                }
                // 混音轨可能比视频短（暂停/丢样本）：按两者较小值插入，
                // 否则 insertTimeRange 抛错走 fallback 丢音频。
                let audioRange = CMTimeRangeMake(start: .zero,
                                                 duration: CMTimeMinimum(asset.duration, at.timeRange.duration))
                try aComp.insertTimeRange(audioRange, of: at, at: .zero)
            } catch { return MixError.cannotRead("合成音频轨失败：\(error.localizedDescription)") }
        }
        guard comp.tracks(withMediaType: .video).first != nil ||
                comp.tracks(withMediaType: .audio).first != nil else {
            return MixError.cannotRead("合成结果为空")
        }
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            return MixError.cannotRead("无法创建导出会话")
        }
        export.outputURL = tmpDest
        export.outputFileType = .mp4
        let expFinished = DispatchSemaphore(value: 0)
        export.exportAsynchronously { expFinished.signal() }
        expFinished.wait()
        guard export.status == .completed else {
            return MixError.cannotRead("导出失败：\(export.error?.localizedDescription ?? "未知错误")")
        }
        try? FileManager.default.removeItem(at: destination)
        do { try FileManager.default.moveItem(at: tmpDest, to: destination) } catch { return error }
        return nil
    }

    /// 麦克风电平表用：从采集回调的 CMSampleBuffer 读出一份采样值。
    static func readFloat(_ sb: CMSampleBuffer) -> [Float]? {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt),
              let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let len = CMBlockBufferGetDataLength(block)
        guard len > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: len)
        let ok = bytes.withUnsafeMutableBufferPointer { ptr -> Bool in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: ptr.baseAddress!) == noErr
        }
        guard ok else { return nil }
        let bits = Int(asbd.pointee.mBitsPerChannel)
        let isFloat = (asbd.pointee.mFormatFlags & kLinearPCMFormatFlagIsFloat) != 0
        return bytes.withUnsafeBufferPointer { buf -> [Float] in
            let base = UnsafeRawPointer(buf.baseAddress!)
            if isFloat, bits == 32 {
                return Array(UnsafeBufferPointer<Float>(start: base.assumingMemoryBound(to: Float.self),
                                                        count: len / MemoryLayout<Float>.size))
            }
            if !isFloat, bits == 16 {
                let ints = Array(UnsafeBufferPointer<Int16>(start: base.assumingMemoryBound(to: Int16.self),
                                                            count: len / 2))
                return ints.map { Float($0) / 32768.0 }
            }
            return []
        }
    }

    /// 交错 float32 立体声 → CMSampleBuffer（48kHz）。
    private static func makeAudioSampleBuffer(interleaved: [Float], ptsSeconds: Double, durationSeconds: Double) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: targetRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size * 2),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size * 2),
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0)
        var fmtDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                       asbd: &asbd,
                                                       layoutSize: 0, layout: nil,
                                                       magicCookieSize: 0, magicCookie: nil,
                                                       extensions: nil,
                                                       formatDescriptionOut: &fmtDesc)
        guard fmtStatus == noErr, let fmtDesc else { return nil }
        let byteCount = interleaved.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil, blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount,
            flags: 0,
            blockBufferOut: &block)
        guard blockStatus == noErr, let block else { return nil }
        let replaceStatus = interleaved.withUnsafeBufferPointer { buf -> OSStatus in
            CMBlockBufferReplaceDataBytes(with: buf.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0,
                                          dataLength: buf.count * MemoryLayout<Float>.size)
        }
        guard replaceStatus == noErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTimeMakeWithSeconds(durationSeconds, preferredTimescale: 48000),
            presentationTimeStamp: CMTimeMakeWithSeconds(ptsSeconds, preferredTimescale: 48000),
            decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block,
                                            dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                                            formatDescription: fmtDesc,
                                            sampleCount: interleaved.count / 2,
                                            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 0, sampleSizeArray: nil,
                                            sampleBufferOut: &sb)
        guard sbStatus == noErr, let sb else { return nil }
        return sb
    }
}
