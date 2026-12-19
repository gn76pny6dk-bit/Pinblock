/// Streaming quadrature demodulator.
///
/// The oscillator sits on a coarse FFT estimate. A one-pole lowpass rejects every
/// partial except the one being measured, and a linear fit to the unwrapped
/// baseband phase gives the residual frequency to sub-0.1 cent precision.
/// Uses a short settle period and a responsive sliding window so the strobe reacts
/// immediately to tuning-hammer turns and tracks fast-decaying treble notes.
final class HeterodyneTracker {
    private(set) var centerFrequency: Double = 0
    private var sampleRate: Double = 0
    private var phase = 0.0
    private var iState = 0.0
    private var qState = 0.0
    private var sampleIndex = 0
    private var times: [Double] = []
    private var iSamples: [Double] = []
    private var qSamples: [Double] = []
    private let decimation = 8

    private var settleSeconds: Double {
        if centerFrequency >= 1500 { return 0.04 }
        if centerFrequency >= 400 { return 0.07 }
        return 0.10
    }

    private var windowSeconds: Double {
        if centerFrequency >= 1500 { return 0.28 }
        if centerFrequency >= 400 { return 0.45 }
        return 0.60
    }

    func reset() {
        centerFrequency = 0
        sampleRate = 0
        phase = 0
        iState = 0
        qState = 0
        sampleIndex = 0
        times.removeAll(keepingCapacity: true)
        iSamples.removeAll(keepingCapacity: true)
        qSamples.removeAll(keepingCapacity: true)
    }

    func start(centerFrequency: Double, sampleRate: Double) {
        reset()
        self.centerFrequency = centerFrequency
        self.sampleRate = sampleRate
    }

    func process(_ samples: [Float]) {
        guard centerFrequency > 0, sampleRate > 0, !samples.isEmpty else { return }
        let cutoff = min(max(10.0, centerFrequency * 0.035), 35.0)
        let alpha = 1 - PB.exp(-2 * PB.pi * cutoff / sampleRate)
        let dPhase = 2 * PB.pi * centerFrequency / sampleRate
        let settle = settleSeconds
        let twoPi = 2 * PB.pi
        for sample in samples {
            let cosine = PB.cos(phase)
            let sine = PB.sin(phase)
            phase += dPhase
            if phase >= twoPi { phase -= twoPi }
            let x = Double(sample)
            iState += alpha * (x * cosine - iState)
            qState += alpha * (x * (-sine) - qState)
            if sampleIndex % decimation == 0 {
                let time = Double(sampleIndex) / sampleRate
                if time >= settle {
                    times.append(time)
                    iSamples.append(iState)
                    qSamples.append(qState)
                }
            }
            sampleIndex += 1
        }
        let maxCount = max(48, Int(sampleRate / Double(decimation) * windowSeconds))
        if times.count > maxCount {
            let drop = times.count - maxCount
            times.removeFirst(drop)
            iSamples.removeFirst(drop)
            qSamples.removeFirst(drop)
        }
    }

    /// Absolute frequency and mean baseband amplitude, once the filter has settled.
    func estimate() -> (frequency: Double, amplitude: Double)? {
        let count = times.count
        guard count >= 28 else { return nil }
        var unwrapped = [Double](repeating: 0, count: count)
        unwrapped[0] = PB.atan2(qSamples[0], iSamples[0])
        var previous = unwrapped[0]
        var amplitude = 0.0
        for index in 0..<count {
            amplitude += (iSamples[index] * iSamples[index] + qSamples[index] * qSamples[index]).squareRoot()
            if index == 0 { continue }
            let angle = PB.atan2(qSamples[index], iSamples[index])
            var delta = angle - previous
            if delta > PB.pi { delta -= 2 * PB.pi }
            if delta < -PB.pi { delta += 2 * PB.pi }
            previous = angle
            unwrapped[index] = unwrapped[index - 1] + delta
        }
        amplitude /= Double(count)
        guard amplitude > 1e-7 else { return nil }

        // Shift times relative to times[0] for numerical stability in the linear fit.
        let t0 = times[0]
        var sumT = 0.0
        var sumP = 0.0
        var sumTT = 0.0
        var sumTP = 0.0
        for index in 0..<count {
            let time = times[index] - t0
            let phase = unwrapped[index]
            sumT += time
            sumP += phase
            sumTT += time * time
            sumTP += time * phase
        }
        let n = Double(count)
        let denominator = n * sumTT - sumT * sumT
        guard abs(denominator) > 1e-12 else { return nil }
        let slope = (n * sumTP - sumT * sumP) / denominator
        let frequency = centerFrequency + slope / (2 * PB.pi)
        guard frequency > 0, frequency.isFinite else { return nil }
        return (frequency, amplitude)
    }
}
