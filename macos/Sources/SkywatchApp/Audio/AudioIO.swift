import Foundation
import AVFoundation

final class AudioIO {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var isMicRunning = false
    private var isEngineStarted = false

    private let uplinkFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private let downlinkFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    private var inputConverter: AVAudioConverter?
    private let playbackQueue = DispatchQueue(label: "com.skywatch.audio.playback")

    var onMicPCM16: ((Data) -> Void)?
    var onMicLevel: ((Double) -> Void)?
    var onAgentLevel: ((Double) -> Void)?

    init() {
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: downlinkFormat)
    }

    func startMic() {
        guard !isMicRunning else { return }
        guard PermissionManager.hasMicrophone() else {
            NSLog("[Skywatch][Audio] Microphone permission not granted.")
            return
        }

        let inputNode = engine.inputNode
        do {
            try inputNode.setVoiceProcessingEnabled(true)
        } catch {
            NSLog("[Skywatch][Audio] Voice processing AEC unavailable: \(error.localizedDescription)")
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            NSLog("[Skywatch][Audio] Invalid hardware mic format.")
            return
        }

        inputConverter = AVAudioConverter(from: hwFormat, to: uplinkFormat)

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.processMicBuffer(buffer)
        }

        ensureEngineStarted()
        isMicRunning = true
        NSLog("[Skywatch][Audio] Mic capture started (AEC enabled, 16kHz PCM16 + RMS metering).")
    }

    func stopMic() {
        guard isMicRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        isMicRunning = false
        onMicLevel?(0.0)
    }

    func enqueueAgentPCM16(_ data: Data) {
        guard !data.isEmpty else { return }
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.ensureEngineStarted()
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
            if self.isEngineStarted {
                self.playerNode.play()
            }
        }
    }

    func shutdown() {
        stopMic()
        playerNode.stop()
        engine.stop()
        isEngineStarted = false
    }

    private func ensureEngineStarted() {
        guard !isEngineStarted else { return }
        do {
            try engine.start()
            playerNode.play()
            isEngineStarted = true
        } catch {
            NSLog("[Skywatch][Audio] Failed to start AVAudioEngine: \(error.localizedDescription)")
        }
    }

    private func processMicBuffer(_ buffer: AVAudioPCMBuffer) {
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
        onMicLevel?(min(1.0, rms * 5.0))

        let byteCount = count * MemoryLayout<Int16>.size
        let data = Data(bytes: samples, count: byteCount)
        onMicPCM16?(data)
    }
}
