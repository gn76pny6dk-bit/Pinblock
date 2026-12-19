import Foundation

public struct PitchReading: Equatable, Sendable {
    public var measuredFrequency: Double
    public var targetFrequency: Double
    public var cents: Double
    public var confidence: Double
    public var rms: Double
    public var levelDB: Double
    public var inputLevel: Double
    public var coarseFrequency: Double
    public var activePartial: Int
    public var isClipping: Bool
    public var isRefined: Bool
    public var detectedMidi: Int?
    public var detectedConfidence: Double
    public var fit: InharmonicityFit?

    public static func silent(
        target: Double,
        rms: Double = 0,
        clipping: Bool = false,
        activePartial: Int = 1,
        detectedMidi: Int? = nil,
        detectedConfidence: Double = 0
    ) -> PitchReading {
        PitchReading(
            measuredFrequency: 0,
            targetFrequency: target,
            cents: 0,
            confidence: 0,
            rms: rms,
            levelDB: InputGain.levelDB(rms: rms),
            inputLevel: InputGain.normalizedLevel(rms: rms),
            coarseFrequency: 0,
            activePartial: activePartial,
            isClipping: clipping,
            isRefined: false,
            detectedMidi: detectedMidi,
            detectedConfidence: detectedConfidence,
            fit: nil
        )
    }
}

public enum InputGain {
    public static let minDB: Double = -6
    public static let maxDB: Double = 24
    public static let defaultDB: Double = 6

    public static func linear(db: Double) -> Float {
        let clamped = min(max(db, -12), 30)
        return Float(PB.pow(10, clamped / 20))
    }

    public static func apply(_ samples: [Float], gainDB: Double) -> (samples: [Float], rms: Double, clipping: Bool) {
        guard !samples.isEmpty else { return ([], 0, false) }
        let gain = linear(db: gainDB)
        var out = [Float](repeating: 0, count: samples.count)
        var sumSq = 0.0
        var clipping = false
        for i in 0..<samples.count {
            let scaled = samples[i] * gain
            let absVal = abs(scaled)
            if absVal >= 0.985 { clipping = true }
            let limited: Float
            if absVal <= 0.90 {
                limited = scaled
            } else {
                // Smooth soft-limiter above 0.90 to avoid harsh harmonic distortion.
                let excess = Double(absVal - 0.90) / 0.15
                let e2x = PB.exp(min(2 * excess, 20))
                let tanhVal = (e2x - 1) / (e2x + 1)
                let mag = Float(0.90 + 0.095 * tanhVal)
                limited = scaled >= 0 ? mag : -mag
            }
            out[i] = limited
            let d = Double(limited)
            sumSq += d * d
        }
        let rms = (sumSq / Double(samples.count)).squareRoot()
        return (out, rms, clipping)
    }

    public static func levelDB(rms: Double) -> Double {
        let clamped = max(rms, 1e-6)
        return 20.0 * PB.ln(clamped) / PB.ln(10.0)
    }

    /// Maps -60 dBFS...0 dBFS to 0...1 for a responsive level meter.
    public static func normalizedLevel(rms: Double) -> Double {
        let db = levelDB(rms: rms)
        return min(1.0, max(0.0, (db + 60.0) / 57.0))
    }
}

struct SampleRing {
    private var storage: [Float]
    private var writeIndex = 0
    private(set) var count = 0

    init(capacity: Int) {
        storage = [Float](repeating: 0, count: max(1, capacity))
    }

    mutating func clear() {
        writeIndex = 0
        count = 0
    }

    mutating func append(_ samples: [Float]) {
        for sample in samples {
            storage[writeIndex] = sample
            writeIndex += 1
            if writeIndex == storage.count { writeIndex = 0 }
            if count < storage.count { count += 1 }
        }
    }

    func suffix(_ length: Int) -> [Float] {
        let n = min(length, count)
        guard n > 0 else { return [] }
        var out = [Float](repeating: 0, count: n)
        let start = (writeIndex - n + storage.count * 2) % storage.count
        for index in 0..<n {
            out[index] = storage[(start + index) % storage.count]
        }
        return out
    }
}

enum RMS {
    static func of(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var acc = 0.0
        for sample in samples {
            let value = Double(sample)
            acc += value * value
        }
        return (acc / Double(samples.count)).squareRoot()
    }
}

public enum Synth {
    public static func sine(
        frequency: Double,
        sampleRate: Double = 48_000,
        seconds: Double,
        amplitude: Float = 0.5
    ) -> [Float] {
        let count = Int(sampleRate * seconds)
        var out = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let time = Double(index) / sampleRate
            out[index] = amplitude * Float(PB.sin(2 * PB.pi * frequency * time))
        }
        return out
    }

    public static func inharmonic(
        f1: Double,
        b: Double,
        partials: Int,
        sampleRate: Double = 48_000,
        seconds: Double,
        shiftCents: Double = 0,
        decay: Double = 0.62,
        fromPartial: Int = 1,
        peakAmplitude: Float = 0.55
    ) -> [Float] {
        let count = Int(sampleRate * seconds)
        var out = [Float](repeating: 0, count: count)
        let scale = Cents.shift(1, by: shiftCents)
        let first = max(1, fromPartial)
        for partial in first...max(first, partials) {
            let frequency = Inharmonicity.partialFrequency(f1: f1, n: partial, b: b) * scale
            if frequency >= sampleRate * 0.48 { break }
            let amplitude = Float(PB.pow(decay, Double(partial)))
            for index in 0..<count {
                let time = Double(index) / sampleRate
                out[index] += amplitude * Float(PB.sin(2 * PB.pi * frequency * time))
            }
        }
        var peak: Float = 0
        for sample in out { peak = max(peak, abs(sample)) }
        if peak > 0.0001 {
            let gain = peakAmplitude / peak
            for index in 0..<count { out[index] *= gain }
        }
        return out
    }
}

enum PartialFitter {
    static func fit(
        samples: [Float],
        sampleRate: Double,
        expectedF1: Double,
        bGuess: Double,
        searchCents: Double = 70
    ) -> InharmonicityFit? {
        let length = Fourier.bestLength(upTo: min(samples.count, 32_768))
        guard length >= 8192, expectedF1 > 0 else { return nil }
        let window = Array(samples.suffix(length))
        let magnitudes = Fourier.magnitudes(of: window)
        let noise = Spectrum.median(magnitudes)
        let prefix = Spectrum.prefixSums(magnitudes)
        var guessF1 = expectedF1
        var guessB = max(0, bGuess)
        var readings: [PartialReading] = []
        for _ in 0..<2 {
            readings = locate(
                magnitudes: magnitudes,
                prefix: prefix,
                fftLength: length,
                sampleRate: sampleRate,
                f1: guessF1,
                b: guessB,
                searchCents: searchCents,
                noise: noise
            )
            guard let fitted = fitInliers(readings) else { return nil }
            readings = fitted.partials
            guessF1 = fitted.f1
            guessB = fitted.b
        }
        let refined = refine(readings: readings, samples: samples, sampleRate: sampleRate)
        guard let finalFit = fitInliers(refined) else { return nil }
        return finalFit
    }

    /// Drop buried partials, then peel off the worst outlier until the series agrees.
    /// High partials have a lot of leverage on B, so one bad peak would tilt the whole fit.
    private static func fitInliers(_ readings: [PartialReading]) -> InharmonicityFit? {
        guard let strongest = readings.map(\.magnitude).max(), strongest > 0 else { return nil }
        var chosen = readings.filter { $0.magnitude >= strongest * 0.05 }
        guard chosen.count >= 3 else { return nil }
        for _ in 0..<6 {
            guard let fitted = Inharmonicity.fit(partials: chosen.map { ($0.n, $0.frequency) }) else { return nil }
            let errors: [(Int, Double)] = chosen.compactMap { reading in
                let predicted = Inharmonicity.partialFrequency(f1: fitted.f1, n: reading.n, b: fitted.b)
                guard let cents = Cents.between(predicted, reading.frequency) else { return nil }
                return (reading.n, abs(cents))
            }
            guard let worst = errors.max(by: { $0.1 < $1.1 }), worst.1 > 0.35, chosen.count > 3 else {
                let residual = Inharmonicity.residualCents(
                    f1: fitted.f1,
                    b: fitted.b,
                    partials: chosen.map { ($0.n, $0.frequency) }
                )
                return InharmonicityFit(f1: fitted.f1, b: fitted.b, residualCents: residual, partials: chosen)
            }
            chosen.removeAll { $0.n == worst.0 }
        }
        return nil
    }

    private static func locate(
        magnitudes: [Float],
        prefix: [Double],
        fftLength: Int,
        sampleRate: Double,
        f1: Double,
        b: Double,
        searchCents: Double,
        noise: Float
    ) -> [PartialReading] {
        var readings: [PartialReading] = []
        for n in 1...10 {
            let predicted = Inharmonicity.partialFrequency(f1: f1, n: n, b: b)
            if predicted > sampleRate * 0.45 { break }
            let window = min(searchCents, Spectrum.safeSearchCents(partial: n, requested: searchCents))
            guard let peak = Spectrum.prominentPeak(
                magnitudes: magnitudes,
                fftLength: fftLength,
                sampleRate: sampleRate,
                near: predicted,
                windowCents: window,
                prefix: prefix,
                globalFloor: noise
            ), peak.localSNR >= 4.0 else { continue }
            readings.append(PartialReading(n: n, frequency: peak.frequency, magnitude: Double(peak.magnitude)))
        }
        return readings
    }

    private static func refine(readings: [PartialReading], samples: [Float], sampleRate: Double) -> [PartialReading] {
        readings.map { reading in
            let tracker = HeterodyneTracker()
            tracker.start(centerFrequency: reading.frequency, sampleRate: sampleRate)
            tracker.process(samples)
            guard let estimate = tracker.estimate() else { return reading }
            return PartialReading(n: reading.n, frequency: estimate.frequency, magnitude: reading.magnitude)
        }
    }
}

public struct NoteDetection: Equatable, Sendable {
    public var midi: Int
    public var confidence: Double
    public var shiftCents: Double
}

enum NoteDetector {
    static func detect(
        magnitudes: [Float],
        fftLength: Int,
        sampleRate: Double,
        tunings: [NoteTuning]
    ) -> Int? {
        detectWithConfidence(
            magnitudes: magnitudes,
            fftLength: fftLength,
            sampleRate: sampleRate,
            tunings: tunings
        )?.midi
    }

    /// Scores all 88 piano keys directly using an inharmonic harmonic-comb template
    /// against local-SNR spectral peaks, with explicit sub-harmonic (octave/12th) rejection.
    static func detectWithConfidence(
        magnitudes: [Float],
        fftLength: Int,
        sampleRate: Double,
        tunings: [NoteTuning],
        prefix: [Double]? = nil,
        globalFloor: Float? = nil
    ) -> NoteDetection? {
        guard !tunings.isEmpty, magnitudes.count > 16, fftLength > 0, sampleRate > 0 else { return nil }
        let minBin = max(2, Int(24.0 * Double(fftLength) / sampleRate))
        let maxBin = min(magnitudes.count - 3, Int(min(12_000.0, sampleRate * 0.45) * Double(fftLength) / sampleRate))
        guard minBin < maxBin else { return nil }

        var maxMag: Float = 0
        var dominantBin = minBin
        for bin in minBin...maxBin where magnitudes[bin] > maxMag {
            maxMag = magnitudes[bin]
            dominantBin = bin
        }
        guard maxMag > 1e-6 else { return nil }

        let floor = globalFloor ?? Spectrum.median(magnitudes)
        let sums = prefix ?? Spectrum.prefixSums(magnitudes)
        let dominantFloor = max(Spectrum.localNoiseFloor(prefix: sums, count: magnitudes.count, bin: dominantBin), Double(floor) * 0.5, 1e-9)
        let dominantSNR = Double(maxMag) / dominantFloor
        guard dominantSNR >= 3.8 else { return nil }

        var bestMidi = 0
        var bestScore = 0.0
        var secondScore = 0.0
        var bestShift = 0.0
        var bestMaxSNR = 0.0

        for tuning in tunings {
            let midi = tuning.midi
            let maxPartial: Int
            switch midi {
            case ..<36: maxPartial = 8
            case ..<72: maxPartial = 6
            case ..<88: maxPartial = 4
            case ..<100: maxPartial = 3
            default: maxPartial = 2
            }

            // Pass 1: find candidate peaks for each partial within +/-75 cents.
            var candidates: [(n: Int, cents: Double, weight: Double)] = []
            candidates.reserveCapacity(maxPartial)
            for n in 1...maxPartial {
                let predicted = Inharmonicity.partialFrequency(f1: tuning.f1, n: n, b: tuning.b)
                if predicted < 24 || predicted > sampleRate * 0.45 { continue }
                let search = min(75.0, Spectrum.safeSearchCents(partial: n, requested: 75.0))
                guard let peak = Spectrum.prominentPeak(
                    magnitudes: magnitudes,
                    fftLength: fftLength,
                    sampleRate: sampleRate,
                    near: predicted,
                    windowCents: search,
                    prefix: sums,
                    globalFloor: floor
                ) else { continue }
                guard peak.localSNR >= 3.2, peak.magnitude >= maxMag * 0.025 else { continue }
                guard let offset = Cents.between(predicted, peak.frequency) else { continue }
                let relMag = Double(peak.magnitude / maxMag)
                let w = relMag * PB.ln(1 + min(peak.localSNR, 60.0))
                candidates.append((n, offset, w))
            }
            guard !candidates.isEmpty else { continue }

            // Find the consistent detuning shift that best aligns the matched partials.
            var chosenShift = candidates[0].cents
            var bestClusterWeight = -1.0
            for candidate in candidates {
                var clusterWeight = 0.0
                var weightedSum = 0.0
                for other in candidates where abs(other.cents - candidate.cents) <= 16.0 {
                    clusterWeight += other.weight
                    weightedSum += other.cents * other.weight
                }
                if clusterWeight > bestClusterWeight {
                    bestClusterWeight = clusterWeight
                    chosenShift = weightedSum / max(clusterWeight, 1e-12)
                }
            }
            guard abs(chosenShift) <= 75.0 else { continue }

            // Pass 2: score the harmonic comb tightly around the shifted fundamental.
            let shiftedF1 = Cents.shift(tuning.f1, by: chosenShift)
            var score = 0.0
            var oddEnergy = 0.0
            var evenEnergy = 0.0
            var tripleEnergy = 0.0
            var nonTripleEnergy = 0.0
            var matchedCount = 0
            var maxSNR = 0.0
            var explainsDominant = false

            for n in 1...maxPartial {
                let predicted = Inharmonicity.partialFrequency(f1: shiftedF1, n: n, b: tuning.b)
                if predicted < 24 || predicted > sampleRate * 0.45 { continue }
                let binWidthHz = sampleRate / Double(fftLength)
                let binCents = 1200.0 * PB.log2((predicted + binWidthHz) / predicted)
                let tightWindow = min(40.0, max(16.0, binCents * 1.15))
                let window = min(tightWindow, Spectrum.safeSearchCents(partial: n, requested: tightWindow))
                guard let peak = Spectrum.prominentPeak(
                    magnitudes: magnitudes,
                    fftLength: fftLength,
                    sampleRate: sampleRate,
                    near: predicted,
                    windowCents: window,
                    prefix: sums,
                    globalFloor: floor
                ) else { continue }
                guard peak.localSNR >= 3.0, peak.magnitude >= maxMag * 0.025 else { continue }

                let relMag = Double(peak.magnitude / maxMag)
                let snrTerm = PB.ln(1 + min(peak.localSNR, 80.0))
                let weight: Double
                if midi < 36 {
                    weight = (n >= 2 && n <= 6) ? 1.0 : (n == 1 ? 0.85 : 0.72)
                } else if midi < 84 {
                    switch n {
                    case 1: weight = 1.25
                    case 2: weight = 1.08
                    case 3: weight = 0.92
                    default: weight = 0.72 / Double(n - 2).squareRoot()
                    }
                } else {
                    switch n {
                    case 1: weight = 1.85
                    case 2: weight = 1.05
                    default: weight = 0.65
                    }
                }

                score += weight * relMag.squareRoot() * snrTerm
                matchedCount += 1
                if peak.localSNR > maxSNR { maxSNR = peak.localSNR }
                if abs(peak.bin - dominantBin) <= 1 {
                    explainsDominant = true
                    score += 0.40 * snrTerm
                }
                if n % 2 == 1 {
                    oddEnergy += relMag
                } else {
                    evenEnergy += relMag
                }
                if n % 3 == 0 {
                    tripleEnergy += relMag
                } else {
                    nonTripleEnergy += relMag
                }
            }

            // Require at least 2 partials below C6 unless it's a strong dominant fundamental (e.g. pure tone / treble).
            if midi < 84 && matchedCount < 2 {
                let singleStrongFundamental = (matchedCount == 1 && oddEnergy > 0.65 && explainsDominant && maxSNR >= 10.0)
                if !singleStrongFundamental { continue }
            }
            if matchedCount == 0 { continue }

            // Sub-harmonic rejection: if virtually all energy sits on even partials (2, 4, 6, 8),
            // this candidate is an octave below the real note.
            if evenEnergy > 0 {
                if oddEnergy < 0.08 * evenEnergy {
                    score *= 0.25
                } else if oddEnergy < 0.18 * evenEnergy && midi < 72 {
                    score *= 0.60
                }
            }
            // 12th-below rejection: if virtually all energy sits on multiples of 3 (3, 6).
            if tripleEnergy > 0 && nonTripleEnergy < 0.08 * tripleEnergy {
                score *= 0.25
            }

            // Slight preference for smaller detuning when scores are close.
            score *= max(0.85, 1.0 - 0.001 * abs(chosenShift))

            if score > bestScore {
                secondScore = bestScore
                bestScore = score
                bestMidi = midi
                bestShift = chosenShift
                bestMaxSNR = maxSNR
            } else if score > secondScore {
                secondScore = score
            }
        }

        guard bestMidi != 0, bestScore >= 1.8, bestMaxSNR >= 4.0 else { return nil }
        let margin = secondScore > 0 ? (bestScore - secondScore) / bestScore : 1.0
        let snrConf = min(1.0, max(0.0, (bestMaxSNR - 3.5) / 14.0))
        let marginConf = min(1.0, max(0.0, margin / 0.22))
        let confidence = min(1.0, snrConf * (0.45 + 0.55 * marginConf))
        return NoteDetection(midi: bestMidi, confidence: confidence, shiftCents: bestShift)
    }
}

public final class LivePitchTracker {
    private var ring = SampleRing(capacity: 48_000)
    private let heterodyne = HeterodyneTracker()
    private var lockedTarget = 0.0
    private var lockedPartial = 1
    private var sampleRate = 0.0
    private var smoothedCents: Double?

    public init() {}

    public func reset() {
        ring.clear()
        heterodyne.reset()
        lockedTarget = 0
        lockedPartial = 1
        sampleRate = 0
        smoothedCents = nil
    }

    /// Direct single-partial tracking (used by unit tests and custom partial callers).
    public func push(
        samples: [Float],
        sampleRate: Double,
        targetFrequency: Double,
        partial: Int,
        searchCents: Double = 100,
        tunings: [NoteTuning] = [],
        detectNote: Bool = false,
        measurePartials: Bool = false,
        expectedF1: Double = 0,
        bGuess: Double = 0,
        gainDB: Double = 0
    ) -> PitchReading {
        if self.sampleRate != sampleRate {
            reset()
            self.sampleRate = sampleRate
        }
        let gained = gainDB == 0
            ? (samples: samples, rms: RMS.of(samples), clipping: samples.contains { abs($0) >= 0.985 })
            : InputGain.apply(samples, gainDB: gainDB)
        ring.append(gained.samples)

        let preferredLength = targetFrequency >= 1500 ? 8_192 : 16_384
        let length = Fourier.bestLength(upTo: min(ring.count, preferredLength))
        guard length >= 4_096, targetFrequency > 0 else {
            return PitchReading.silent(
                target: targetFrequency,
                rms: gained.rms,
                clipping: gained.clipping,
                activePartial: partial
            )
        }

        let window = ring.suffix(length)
        let magnitudes = Fourier.magnitudes(of: window)
        let globalFloor = Spectrum.median(magnitudes)
        let prefix = Spectrum.prefixSums(magnitudes)

        let detection: NoteDetection?
        if detectNote && gained.rms >= 0.0004 {
            detection = NoteDetector.detectWithConfidence(
                magnitudes: magnitudes,
                fftLength: length,
                sampleRate: sampleRate,
                tunings: tunings,
                prefix: prefix,
                globalFloor: globalFloor
            )
        } else {
            detection = nil
        }

        let windowCents = Spectrum.safeSearchCents(partial: partial, requested: searchCents)
        guard gained.rms >= 0.00035,
              let peak = Spectrum.prominentPeak(
                  magnitudes: magnitudes,
                  fftLength: length,
                  sampleRate: sampleRate,
                  near: targetFrequency,
                  windowCents: windowCents,
                  prefix: prefix,
                  globalFloor: globalFloor
              ),
              peak.localSNR >= 3.2 else {
            smoothedCents = nil
            return PitchReading.silent(
                target: targetFrequency,
                rms: gained.rms,
                clipping: gained.clipping,
                activePartial: partial,
                detectedMidi: detection?.midi,
                detectedConfidence: detection?.confidence ?? 0
            )
        }

        return refineAndBuildReading(
            gainedSamples: gained.samples,
            rms: gained.rms,
            clipping: gained.clipping,
            sampleRate: sampleRate,
            targetFrequency: targetFrequency,
            partial: partial,
            peak: peak,
            detection: detection,
            measurePartials: measurePartials,
            expectedF1: expectedF1,
            bGuess: bGuess
        )
    }

    /// Automatic multi-partial tracking for a piano key: picks the strongest clean partial
    /// for the key's register, refines it to sub-0.1 cent, and runs independent 88-key auto-note detection.
    public func pushNote(
        samples: [Float],
        sampleRate: Double,
        midi: Int,
        f1Target: Double,
        b: Double,
        overshootCents: Double = 0,
        searchCents: Double = 90,
        tunings: [NoteTuning] = [],
        detectNote: Bool = true,
        measurePartials: Bool = false,
        gainDB: Double = 0
    ) -> PitchReading {
        if self.sampleRate != sampleRate {
            reset()
            self.sampleRate = sampleRate
        }
        let gained = gainDB == 0
            ? (samples: samples, rms: RMS.of(samples), clipping: samples.contains { abs($0) >= 0.985 })
            : InputGain.apply(samples, gainDB: gainDB)
        ring.append(gained.samples)

        let defaultPartial = NotePitch.suggestedPartial(midi: midi)
        let defaultTarget = PitchRaise.targetFrequency(
            finalFrequency: Inharmonicity.partialFrequency(f1: f1Target, n: defaultPartial, b: b),
            overshootCents: overshootCents
        )

        // Use 16384 for bass/midrange (high frequency resolution) and 8192 for high treble (fast decay tracking).
        let preferredLength = midi >= 84 ? 8_192 : 16_384
        let length = Fourier.bestLength(upTo: min(ring.count, preferredLength))
        guard length >= 4_096, f1Target > 0 else {
            return PitchReading.silent(
                target: defaultTarget,
                rms: gained.rms,
                clipping: gained.clipping,
                activePartial: defaultPartial
            )
        }

        let window = ring.suffix(length)
        let magnitudes = Fourier.magnitudes(of: window)
        let globalFloor = Spectrum.median(magnitudes)
        let prefix = Spectrum.prefixSums(magnitudes)

        // Always run NoteDetector independently of whether the currently selected note is sounding!
        let detection: NoteDetection?
        if detectNote && gained.rms >= 0.0004 {
            // For auto-note detection, use full 16384 resolution when available so bass notes separate cleanly.
            if length < 16_384 && ring.count >= 16_384 {
                let detWindow = ring.suffix(16_384)
                let detMags = Fourier.magnitudes(of: detWindow)
                detection = NoteDetector.detectWithConfidence(
                    magnitudes: detMags,
                    fftLength: 16_384,
                    sampleRate: sampleRate,
                    tunings: tunings
                )
            } else {
                detection = NoteDetector.detectWithConfidence(
                    magnitudes: magnitudes,
                    fftLength: length,
                    sampleRate: sampleRate,
                    tunings: tunings,
                    prefix: prefix,
                    globalFloor: globalFloor
                )
            }
        } else {
            detection = nil
        }

        guard gained.rms >= 0.00035 else {
            smoothedCents = nil
            return PitchReading.silent(
                target: defaultTarget,
                rms: gained.rms,
                clipping: gained.clipping,
                activePartial: defaultPartial,
                detectedMidi: detection?.midi,
                detectedConfidence: detection?.confidence ?? 0
            )
        }

        // Automatically choose the strongest clean partial for this register.
        let candidates = NotePitch.trackingPartials(midi: midi)
        var bestCandidate: (partial: Int, target: Double, peak: SpectralPeak, quality: Double)?
        for (rank, partial) in candidates.enumerated() {
            let baseFreq = Inharmonicity.partialFrequency(f1: f1Target, n: partial, b: b)
            let target = PitchRaise.targetFrequency(finalFrequency: baseFreq, overshootCents: overshootCents)
            if target < 24 || target > sampleRate * 0.45 { continue }
            let windowCents = Spectrum.safeSearchCents(partial: partial, requested: searchCents)
            guard let peak = Spectrum.prominentPeak(
                magnitudes: magnitudes,
                fftLength: length,
                sampleRate: sampleRate,
                near: target,
                windowCents: windowCents,
                prefix: prefix,
                globalFloor: globalFloor
            ), peak.localSNR >= 3.2 else { continue }
            // Prefer higher SNR, higher magnitude, slight preference for already-locked partial for hysteresis.
            let hysteresis = (partial == lockedPartial) ? 1.15 : 1.0
            let rankBias = 1.0 - Double(rank) * 0.06
            let quality = PB.ln(1 + min(peak.localSNR, 80.0)) * Double(peak.magnitude).squareRoot() * hysteresis * rankBias
            if bestCandidate == nil || quality > bestCandidate!.quality {
                bestCandidate = (partial, target, peak, quality)
            }
        }

        guard let chosen = bestCandidate else {
            smoothedCents = nil
            return PitchReading.silent(
                target: defaultTarget,
                rms: gained.rms,
                clipping: gained.clipping,
                activePartial: defaultPartial,
                detectedMidi: detection?.midi,
                detectedConfidence: detection?.confidence ?? 0
            )
        }

        return refineAndBuildReading(
            gainedSamples: gained.samples,
            rms: gained.rms,
            clipping: gained.clipping,
            sampleRate: sampleRate,
            targetFrequency: chosen.target,
            partial: chosen.partial,
            peak: chosen.peak,
            detection: detection,
            measurePartials: measurePartials,
            expectedF1: f1Target,
            bGuess: b
        )
    }

    private func refineAndBuildReading(
        gainedSamples: [Float],
        rms: Double,
        clipping: Bool,
        sampleRate: Double,
        targetFrequency: Double,
        partial: Int,
        peak: SpectralPeak,
        detection: NoteDetection?,
        measurePartials: Bool,
        expectedF1: Double,
        bGuess: Double
    ) -> PitchReading {
        let targetMoved: Bool
        if lockedTarget <= 0 || lockedPartial != partial {
            targetMoved = true
        } else if let delta = Cents.between(lockedTarget, targetFrequency) {
            targetMoved = abs(delta) > 1.5
        } else {
            targetMoved = true
        }

        let centerDrifted = abs(peak.frequency - heterodyne.centerFrequency) > max(4.0, targetFrequency * 0.012)
        if targetMoved || centerDrifted {
            heterodyne.start(centerFrequency: peak.frequency, sampleRate: sampleRate)
            // Feed only the recent 0.5 s so a new note never drags in stale audio from the previous note.
            let seedCount = min(ring.count, Int(sampleRate * 0.50))
            heterodyne.process(ring.suffix(seedCount))
            lockedTarget = targetFrequency
            lockedPartial = partial
            if targetMoved {
                smoothedCents = nil
            }
        } else {
            heterodyne.process(gainedSamples)
        }

        let refined = heterodyne.estimate()
        // Sanity check: reject refined frequency if it wandered wildly outside the peak neighborhood.
        let useRefined: Bool
        if let refined, let diff = Cents.between(peak.frequency, refined.frequency), abs(diff) < 45 {
            useRefined = true
        } else {
            useRefined = false
        }
        let measured = useRefined ? refined!.frequency : peak.frequency
        let rawCents = Cents.between(targetFrequency, measured) ?? 0

        // Gentle exponential smoothing for rock-steady strobe without sluggishness.
        let cents: Double
        if let previous = smoothedCents, abs(rawCents - previous) < 12.0 {
            let alpha = useRefined ? 0.38 : 0.50
            cents = previous + alpha * (rawCents - previous)
        } else {
            cents = rawCents
        }
        smoothedCents = cents

        // Confidence from local spectral SNR and RMS (no harsh fixed amplitude cutoff).
        let snrConfidence = min(1.0, max(0.0, (peak.localSNR - 3.0) / 14.0))
        let rmsConfidence = min(1.0, max(0.0, (rms - 0.00035) / 0.0018))
        var confidence = snrConfidence * (0.35 + 0.65 * rmsConfidence)
        if !useRefined {
            confidence *= 0.75
        }

        var fit: InharmonicityFit?
        if measurePartials, expectedF1 > 0 {
            fit = PartialFitter.fit(
                samples: ring.suffix(min(ring.count, 48_000)),
                sampleRate: sampleRate,
                expectedF1: expectedF1,
                bGuess: bGuess
            )
        }

        return PitchReading(
            measuredFrequency: measured,
            targetFrequency: targetFrequency,
            cents: cents,
            confidence: confidence,
            rms: rms,
            levelDB: InputGain.levelDB(rms: rms),
            inputLevel: InputGain.normalizedLevel(rms: rms),
            coarseFrequency: peak.frequency,
            activePartial: partial,
            isClipping: clipping,
            isRefined: useRefined,
            detectedMidi: detection?.midi,
            detectedConfidence: detection?.confidence ?? 0,
            fit: fit
        )
    }
}
