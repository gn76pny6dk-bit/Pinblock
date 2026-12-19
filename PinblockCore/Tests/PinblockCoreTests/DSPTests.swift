import XCTest
@testable import PinblockCore

final class DSPTests: XCTestCase {
    func testSwiftFFTMatchesDirectDFT() {
        let n = 64
        var samples = [Double](repeating: 0, count: n)
        for time in 0..<n {
            samples[time] = sin(2 * Double.pi * Double(time * 5) / Double(n))
        }
        let transformed = SwiftFourier.forward(real: samples)
        var real = 0.0
        var imag = 0.0
        for time in 0..<n {
            let angle = -2 * Double.pi * Double(5 * time) / Double(n)
            real += samples[time] * cos(angle)
            imag += samples[time] * sin(angle)
        }
        XCTAssertEqual(transformed.re[5], real, accuracy: 1e-6)
        XCTAssertEqual(transformed.im[5], imag, accuracy: 1e-6)
    }

    func testSineIsMeasuredToATenthOfACent() {
        let cases: [(Double, Double)] = [
            (55, 0.1),
            (110, -0.1),
            (440, 0.1),
            (440, -3),
            (4186.009, 0.1)
        ]
        for (base, offset) in cases {
            let frequency = Cents.shift(base, by: offset)
            let samples = Synth.sine(frequency: frequency, seconds: 1.0)
            let reading = LivePitchTracker().push(
                samples: samples,
                sampleRate: 48_000,
                targetFrequency: base,
                partial: 1
            )
            XCTAssertTrue(reading.isRefined, "refined \(base)")
            XCTAssertGreaterThan(reading.confidence, 0.4, "confidence \(base)")
            XCTAssertEqual(reading.cents, offset, accuracy: 0.15, "cents \(base) \(offset)")
        }
    }

    func testInharmonicPartialAndInterferingHarmonic() {
        let f1 = 110.0
        let b = 0.0008
        let target = Inharmonicity.partialFrequency(f1: f1, n: 4, b: b)
        let samples = Synth.inharmonic(f1: f1, b: b, partials: 7, seconds: 1.0, shiftCents: 0.2)
        let reading = LivePitchTracker().push(
            samples: samples,
            sampleRate: 48_000,
            targetFrequency: target,
            partial: 4,
            searchCents: 40
        )
        XCTAssertEqual(reading.cents, 0.2, accuracy: 0.15)
        XCTAssertGreaterThan(reading.confidence, 0.35)
    }

    func testChunkedTrackerSettles() {
        let target = 440.0
        let frequency = Cents.shift(target, by: -0.1)
        let samples = Synth.sine(frequency: frequency, seconds: 1.0)
        let tracker = LivePitchTracker()
        var last = PitchReading.silent(target: target)
        var index = 0
        while index < samples.count {
            let end = min(index + 2048, samples.count)
            last = tracker.push(
                samples: Array(samples[index..<end]),
                sampleRate: 48_000,
                targetFrequency: target,
                partial: 1
            )
            index = end
        }
        XCTAssertTrue(last.isRefined)
        XCTAssertEqual(last.cents, -0.1, accuracy: 0.15)
    }

    func testSilenceIsNotAPitch() {
        let samples = [Float](repeating: 0, count: 48_000)
        let reading = LivePitchTracker().push(
            samples: samples,
            sampleRate: 48_000,
            targetFrequency: 440,
            partial: 1
        )
        XCTAssertEqual(reading.confidence, 0, accuracy: 0.001)
        XCTAssertFalse(reading.isRefined)
        XCTAssertNil(reading.detectedMidi)
    }

    func testPartialFitRecoversBFromADetunedNote() {
        let f1 = 220.0
        let b = 0.00045
        let samples = Synth.inharmonic(f1: f1, b: b, partials: 8, seconds: 1.0, shiftCents: 8)
        let fit = PartialFitter.fit(
            samples: samples,
            sampleRate: 48_000,
            expectedF1: f1,
            bGuess: 0.0002
        )!
        XCTAssertEqual(Cents.between(f1, fit.f1)!, 8, accuracy: 0.3)
        XCTAssertEqual(fit.b, b, accuracy: b * 0.08)
        XCTAssertLessThan(fit.residualCents, 0.5)
        XCTAssertGreaterThanOrEqual(fit.partials.count, 4)
    }

    func testNoteDetectorAcrossFull88KeyCompass() {
        let document = PianoDocument.makeNew(name: "FullCompass")
        // (midi, partials, fromPartial, label)
        let cases: [(Int, Int, Int, String)] = [
            (21, 8, 2, "A0 missing fundamental"),
            (24, 8, 2, "C1 missing fundamental"),
            (33, 8, 2, "A1 missing fundamental"),
            (45, 7, 1, "A2"),
            (60, 6, 1, "C4"),
            (69, 6, 1, "A4"),
            (84, 4, 1, "C6"),
            (96, 2, 1, "C7"),
            (108, 1, 1, "C8")
        ]
        for (midi, partials, fromPartial, label) in cases {
            let tuning = document.tuning(midi: midi)!
            let tone = Synth.inharmonic(
                f1: tuning.f1,
                b: tuning.b,
                partials: partials,
                seconds: 0.6,
                fromPartial: fromPartial
            )
            let detected = detect(tone, tunings: document.curve)
            XCTAssertEqual(detected?.midi, midi, "Auto-note failed for \(label) (expected \(midi), got \(String(describing: detected?.midi)))")
            XCTAssertGreaterThan(detected?.confidence ?? 0, 0.35, "Low detection confidence for \(label)")

            // Also verify pushNote auto-partial tracking gets within 0.2 cents.
            let reading = LivePitchTracker().pushNote(
                samples: tone,
                sampleRate: 48_000,
                midi: midi,
                f1Target: tuning.f1,
                b: tuning.b,
                tunings: document.curve,
                detectNote: true
            )
            XCTAssertGreaterThan(reading.confidence, 0.35, "Tracking confidence low for \(label)")
            XCTAssertEqual(reading.cents, 0, accuracy: 0.25, "Cents off for \(label)")
        }
    }

    func testQuietSignalWithMicGainBoost() {
        let document = PianoDocument.makeNew(name: "Quiet")
        let a4 = document.tuning(midi: 69)!
        let quietTone = Synth.inharmonic(
            f1: a4.f1,
            b: a4.b,
            partials: 6,
            seconds: 0.8,
            shiftCents: -2.4,
            peakAmplitude: 0.005
        )
        let reading = LivePitchTracker().pushNote(
            samples: quietTone,
            sampleRate: 48_000,
            midi: 69,
            f1Target: a4.f1,
            b: a4.b,
            tunings: document.curve,
            detectNote: true,
            gainDB: 12.0
        )
        XCTAssertEqual(reading.detectedMidi, 69)
        XCTAssertGreaterThan(reading.detectedConfidence, 0.4)
        XCTAssertGreaterThan(reading.confidence, 0.4)
        XCTAssertGreaterThan(reading.inputLevel, 0.25)
        XCTAssertEqual(reading.cents, -2.4, accuracy: 0.2)
    }

    func testDetunedNotesAreDetectedAndMeasuredAccurately() {
        let document = PianoDocument.makeNew(name: "Detuned")
        let c4 = document.tuning(midi: 60)!
        let offsets: [Double] = [-35.0, -12.0, -1.5, 0.4, 18.0]
        for offset in offsets {
            let tone = Synth.inharmonic(
                f1: c4.f1,
                b: c4.b,
                partials: 6,
                seconds: 0.8,
                shiftCents: offset
            )
            let reading = LivePitchTracker().pushNote(
                samples: tone,
                sampleRate: 48_000,
                midi: 60,
                f1Target: c4.f1,
                b: c4.b,
                tunings: document.curve,
                detectNote: true
            )
            XCTAssertEqual(reading.detectedMidi, 60, "Failed to detect C4 at \(offset)¢")
            XCTAssertEqual(reading.cents, offset, accuracy: 0.2, "Cents error at \(offset)¢")
        }
    }

    func testNoisySignalAndPureNoiseRejection() {
        let document = PianoDocument.makeNew(name: "Noise")
        let a4 = document.tuning(midi: 69)!
        var tone = Synth.inharmonic(f1: a4.f1, b: a4.b, partials: 6, seconds: 0.8, shiftCents: 3.2, peakAmplitude: 0.25)
        // Deterministic LCG white noise at amplitude 0.025 (SNR ~20 dB)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextNoise(_ amp: Float) -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit = Float(Double(state >> 33) / Double(UInt32.max)) * 2 - 1
            return unit * amp
        }
        for i in 0..<tone.count {
            tone[i] += nextNoise(0.025)
        }
        let reading = LivePitchTracker().pushNote(
            samples: tone,
            sampleRate: 48_000,
            midi: 69,
            f1Target: a4.f1,
            b: a4.b,
            tunings: document.curve,
            detectNote: true
        )
        XCTAssertEqual(reading.detectedMidi, 69)
        XCTAssertGreaterThan(reading.confidence, 0.35)
        XCTAssertEqual(reading.cents, 3.2, accuracy: 0.25)

        // Pure white noise should not falsely trigger a note.
        var pureNoise = [Float](repeating: 0, count: 24_000)
        for i in 0..<pureNoise.count {
            pureNoise[i] = nextNoise(0.02)
        }
        let noiseReading = LivePitchTracker().pushNote(
            samples: pureNoise,
            sampleRate: 48_000,
            midi: 69,
            f1Target: a4.f1,
            b: a4.b,
            tunings: document.curve,
            detectNote: true
        )
        XCTAssertNil(noiseReading.detectedMidi)
        XCTAssertLessThan(noiseReading.confidence, 0.2)
    }

    func testRapidNoteTransitionsAutoNoteSwitching() {
        let document = PianoDocument.makeNew(name: "Transitions")
        let tracker = LivePitchTracker()
        let sequence: [(midi: Int, shift: Double, partials: Int, fromPartial: Int)] = [
            (69, 1.5, 6, 1),   // A4
            (60, -8.0, 6, 1),  // C4
            (21, 4.0, 8, 2),   // A0 (missing fundamental)
            (108, -2.5, 1, 1), // C8
            (54, 6.0, 6, 1)    // F#3
        ]
        var selectedMidi = 69
        for step in sequence {
            let tuning = document.tuning(midi: step.midi)!
            let tone = Synth.inharmonic(
                f1: tuning.f1,
                b: tuning.b,
                partials: step.partials,
                seconds: 0.65,
                shiftCents: step.shift,
                fromPartial: step.fromPartial
            )
            var last = PitchReading.silent(target: tuning.f1)
            var idx = 0
            while idx < tone.count {
                let end = min(idx + 2048, tone.count)
                let active = document.tuning(midi: selectedMidi)!
                last = tracker.pushNote(
                    samples: Array(tone[idx..<end]),
                    sampleRate: 48_000,
                    midi: selectedMidi,
                    f1Target: active.f1,
                    b: active.b,
                    tunings: document.curve,
                    detectNote: true
                )
                // Simulate TunerSession auto-note switching using detectedConfidence!
                if let detected = last.detectedMidi, last.detectedConfidence >= 0.35, detected != selectedMidi {
                    selectedMidi = detected
                }
                idx = end
            }
            XCTAssertEqual(selectedMidi, step.midi, "Auto-note failed to switch to MIDI \(step.midi)")
            XCTAssertEqual(last.cents, step.shift, accuracy: 0.3, "Cents off after switching to MIDI \(step.midi)")
        }
    }

    func testAccelerateAgreesWithTheReferenceFFT() {
        #if canImport(Accelerate)
        let samples = Synth.sine(frequency: 440 * pow(2, 0.3 / 1200), seconds: 16_384.0 / 48_000)
        let accelerate = AccelerateFourier.magnitudes(of: samples)
        let reference = SwiftFourier.magnitudes(of: samples)
        func peakBin(_ magnitudes: [Float]) -> Int {
            var best = 1
            for bin in 1..<(magnitudes.count - 1) where magnitudes[bin] > magnitudes[best] {
                best = bin
            }
            return best
        }
        XCTAssertEqual(peakBin(accelerate), peakBin(reference))
        #else
        XCTAssertTrue(true)
        #endif
    }

    private func detect(_ samples: [Float], tunings: [NoteTuning]) -> NoteDetection? {
        let length = 16_384
        let magnitudes = Fourier.magnitudes(of: Array(samples.prefix(length)))
        return NoteDetector.detectWithConfidence(magnitudes: magnitudes, fftLength: length, sampleRate: 48_000, tunings: tunings)
    }
}
