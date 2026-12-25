import Foundation
import AVFoundation

final class AudioIO {
    private let inputEngine = AVAudioEngine()
    private let outputEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()

    private var isMicRunning = false
    private var isOutputStarted = false

    private let uplinkFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private let downlinkFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    private var inputConverter: AVAudioConverter?
    private let playbackQueue = DispatchQueue(label: "com.skywatch.audio.playback")
    private let pttLock = NSLock()
    private var isRecordingPTT = false
    private var pttBuffer = Data()

    var onMicPCM16: ((Data) -> Void)?
    var onMicLevel: ((Double) -> Void)?
    var onAgentLevel: ((Double) -> Void)?

    func startPushToTalk() {
        pttLock.lock()
        pttBuffer.removeAll(keepingCapacity: true)
        isRecordingPTT = true
        pttLock.unlock()
        startMic()
    }

    func stopPushToTalkAndBuildWAV() -> Data? {
        pttLock.lock()
        isRecordingPTT = false
        let pcm = pttBuffer
        pttBuffer.removeAll(keepingCapacity: false)
        pttLock.unlock()
        stopMic()
        // Require at least ~150ms of 16kHz Int16 mono PCM (4800 bytes)
        guard pcm.count >= 4800 else { return nil }
        return Self.wrapPCM16AsWAV(pcm, sampleRate: 16_000, channels: 1)
    }

    private static func wrapPCM16AsWAV(_ pcm: Data, sampleRate: UInt32, channels: UInt16) -> Data {
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm.count)
        let chunkSize = 36 + dataSize

        var wav = Data(capacity: 44 + pcm.count)
        wav.append(contentsOf: "RIFF".utf8)
        wav.append(withUnsafeBytes(of: chunkSize.littleEndian) { Data($0) })
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.append(withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) }) // PCM
        wav.append(withUnsafeBytes(of: channels.littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: sampleRate.littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: byteRate.littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: blockAlign.littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: bitsPerSample.littleEndian) { Data($0) })
        wav.append(contentsOf: "data".utf8)
        wav.append(withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })
        wav.append(pcm)
        return wav
    }

    init() {
        // Keep playback on a dedicated AVAudioEngine so toggling VoiceProcessing or
        // Bluetooth/USB mic devices on Mac mini never breaks speaker playback or vice versa.
        outputEngine.attach(playerNode)
        outputEngine.connect(playerNode, to: outputEngine.mainMixerNode, format: downlinkFormat)
    }

    func startMic() {
        guard !isMicRunning else { return }
        guard PermissionManager.hasMicrophone() else {
            NSLog("[Skywatch][Audio] Microphone permission not granted.")
            return
        }

        inputEngine.stop()
        inputEngine.reset()

        let inputNode = inputEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            NSLog("[Skywatch][Audio] Invalid hardware mic format: \(hwFormat)")
            return
        }

        // Prepare a clean Float32 mono format matching hardware sample rate if multi-channel,
        // then convert cleanly to 16kHz Int16 mono PCM.
        inputConverter = AVAudioConverter(from: hwFormat, to: uplinkFormat)

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1600, format: hwFormat) { [weak self] buffer, _ in
            self?.processMicBuffer(buffer)
        }

        do {
            inputEngine.prepare()
            try inputEngine.start()
            isMicRunning = true
            NSLog("[Skywatch][Audio] Mic capture started (\(hwFormat.sampleRate)Hz, \(hwFormat.channelCount)ch -> 16kHz PCM16).")
        } catch {
            NSLog("[Skywatch][Audio] Failed to start inputEngine: \(error.localizedDescription)")
        }
    }

    func stopMic() {
        guard isMicRunning else { return }
        inputEngine.inputNode.removeTap(onBus: 0)
        inputEngine.stop()
        isMicRunning = false
        onMicLevel?(0.0)
    }

    func enqueueAgentPCM16(_ data: Data) {
        guard !data.isEmpty else { return }
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.ensureOutputStarted()
            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }

            let sampleCount = data.count / MemoryLayout<Int16>.size
            guard sampleCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: self.downlinkFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
                  let channelData = buffer.floatChannelData?[0] else {
                return
            }
            buffer.frameLength = AVAudioFrameCount(sampleCount)

            var sumSq: Double = 0
            data.withUnsafeBytes { rawBuf in
                let samples = rawBuf.bindMemory(to: Int16.self)
                for i in 0..<sampleCount {
                    let f = Float(samples[i]) / 32768.0
                    channelData[i] = f
                    sumSq += Double(f * f)
                }
            }
            let rms = sqrt(sumSq / Double(max(1, sampleCount)))
            let normalized = min(1.0, rms * 4.5)
            self.onAgentLevel?(normalized)

            self.playerNode.scheduleBuffer(buffer) { [weak self] in
                self?.onAgentLevel?(0.0)
            }
        }
    }

    func flushPlayback() {
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.playerNode.stop()
            self.onAgentLevel?(0.0)
            if self.isOutputStarted {
                self.playerNode.play()
            }
        }
    }

    func shutdown() {
        stopMic()
        playerNode.stop()
        outputEngine.stop()
        isOutputStarted = false
    }

    private func ensureOutputStarted() {
        guard !isOutputStarted else { return }
        do {
            outputEngine.prepare()
            try outputEngine.start()
            playerNode.play()
            isOutputStarted = true
        } catch {
            NSLog("[Skywatch][Audio] Failed to start outputEngine: \(error.localizedDescription)")
        }
    }

    private func processMicBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }

        // Fast, bulletproof software downmix + linear resample to 16kHz mono Int16 PCM
        // (avoids AVAudioConverter edge-case failures on Mac mini multi-channel / Bluetooth mics).
        if let floatChannels = buffer.floatChannelData {
            let channels = Int(buffer.format.channelCount)
            let srcRate = buffer.format.sampleRate
            let dstRate = 16_000.0
            let outCount = max(1, Int((Double(frameCount) * dstRate / srcRate).rounded()))

            var pcm = [Int16](repeating: 0, count: outCount)
            var sumSq: Double = 0

            for j in 0..<outCount {
                let srcPos = Double(j) * srcRate / dstRate
                let i0 = min(frameCount - 1, Int(srcPos))
                let i1 = min(frameCount - 1, i0 + 1)
                let frac = Float(srcPos - Double(i0))

                var sample: Float = 0
                for ch in 0..<channels {
                    let s0 = floatChannels[ch][i0]
                    let s1 = floatChannels[ch][i1]
                    sample += s0 * (1.0 - frac) + s1 * frac
                }
                sample /= Float(max(1, channels))
                let clamped = max(-1.0, min(1.0, sample))
                sumSq += Double(clamped * clamped)
                pcm[j] = Int16(clamped * 32767.0)
            }

            let rms = sqrt(sumSq / Double(outCount))
            onMicLevel?(min(1.0, rms * 5.5))

            let data = pcm.withUnsafeBytes { Data($0) }
            deliverMicPCM16(data)
            return
        }

        // Fallback to AVAudioConverter for non-float hardware buffers
        guard let converter = inputConverter else { return }
        let ratio = uplinkFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(max(1, Int(Double(buffer.frameLength) * ratio) + 16))
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: uplinkFormat, frameCapacity: outFrames) else { return }

        var error: NSError?
        var provided = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }

        let status = converter.convert(to: outBuffer, error: &error, withInputFrom: inputBlock)
        guard status != .error, outBuffer.frameLength > 0, let int16Ptr = outBuffer.int16ChannelData else {
            return
        }

        let count = Int(outBuffer.frameLength)
        let samples = int16Ptr[0]
        var sumSq: Double = 0
        for i in 0..<count {
            let f = Double(samples[i]) / 32768.0
            sumSq += f * f
        }
        let rms = sqrt(sumSq / Double(max(1, count)))
        onMicLevel?(min(1.0, rms * 5.5))

        let data = Data(bytes: samples, count: count * MemoryLayout<Int16>.size)
        deliverMicPCM16(data)
    }

    private func deliverMicPCM16(_ data: Data) {
        pttLock.lock()
        let ptt = isRecordingPTT
        if ptt {
            pttBuffer.append(data)
        }
        pttLock.unlock()
        if !ptt {
            onMicPCM16?(data)
        }
    }
}
