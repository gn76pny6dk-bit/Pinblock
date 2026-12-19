import AVFoundation
import Foundation

final class AudioCapture: @unchecked Sendable {
    var onSamples: (@Sendable ([Float], Double) -> Void)?
    private let engine = AVAudioEngine()
    private var tapInstalled = false

    func start(initialGainDB: Double = 6.0) throws {
        let session = AVAudioSession.sharedInstance()
        do {
            // Use .record + .measurement with no Bluetooth HFP so iPhone uses the
            // clean built-in microphone at full bandwidth instead of 8/16 kHz headset audio.
            try session.setCategory(.record, mode: .measurement, options: [])
        } catch {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
        }
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
        applyHardwareGain(gainDB: initialGainDB)

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CaptureError.noInput
        }
        if engine.isRunning {
            engine.stop()
        }
        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.emit(buffer)
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
    }

    func applyHardwareGain(gainDB: Double) {
        let session = AVAudioSession.sharedInstance()
        guard session.isInputGainSettable else { return }
        // Map -6..0 dB -> 0.55..0.85, and 0..+24 dB -> 0.85..1.0 so the hardware preamp
        // stays clean and responsive while software gain provides smooth calibrated boost.
        let normalized: Float
        if gainDB <= 0 {
            let t = Float(max(-6.0, gainDB) + 6.0) / 6.0
            normalized = 0.55 + 0.30 * t
        } else {
            let t = Float(min(24.0, gainDB)) / 24.0
            normalized = 0.85 + 0.15 * t
        }
        try? session.setInputGain(min(1.0, max(0.0, normalized)))
    }

    func stop() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func emit(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frames > 0, channelCount > 0 else { return }
        var mono = [Float](repeating: 0, count: frames)
        if channelCount == 1 {
            for frame in 0..<frames {
                mono[frame] = channels[0][frame]
            }
        } else {
            let inv = 1.0 / Double(channelCount)
            for frame in 0..<frames {
                var sum = 0.0
                for channel in 0..<channelCount {
                    sum += Double(channels[channel][frame])
                }
                mono[frame] = Float(sum * inv)
            }
        }
        onSamples?(mono, buffer.format.sampleRate)
    }

    enum CaptureError: LocalizedError {
        case noInput
        var errorDescription: String? {
            "No microphone input. Pitch detection needs a physical iPhone or iPad."
        }
    }
}
