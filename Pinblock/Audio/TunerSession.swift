import AVFoundation
import Foundation
import Observation
import PinblockCore
import UIKit

enum MicPermission: Equatable {
    case unknown
    case granted
    case denied
}

enum ListenMode: Equatable {
    case tune
    case measure
}

struct AnalysisSnapshot: Equatable {
    var midi: Int = NotePitch.a4Midi
    var f1Target: Double = 440
    var b: Double = 0.0007
    var overshootCents: Double = 0
    var searchCents: Double = 90
    var tunings: [NoteTuning] = []
    var detectNote: Bool = true
    var measurePartials: Bool = false
    var gainDB: Double = InputGain.defaultDB
}

final class AnalysisBridge: @unchecked Sendable {
    var onResult: ((PitchReading) -> Void)?
    private let queue = DispatchQueue(label: "pinblock.analysis", qos: .userInteractive)
    private let lock = NSLock()
    private var snapshot = AnalysisSnapshot()
    private let tracker = LivePitchTracker()
    private var measureCounter = 0

    func update(_ snapshot: AnalysisSnapshot) {
        lock.lock()
        self.snapshot = snapshot
        lock.unlock()
    }

    func submit(samples: [Float], sampleRate: Double) {
        queue.async { [weak self] in
            self?.process(samples, sampleRate)
        }
    }

    private func process(_ samples: [Float], _ sampleRate: Double) {
        // If iOS delivers a large callback buffer (e.g. 4096 frames), process in
        // 2048-sample overlapping hops so the strobe and auto-note update smoothly.
        let hopSize = 2048
        if samples.count > hopSize {
            var offset = 0
            while offset < samples.count {
                let end = min(offset + hopSize, samples.count)
                processChunk(Array(samples[offset..<end]), sampleRate)
                offset = end
            }
        } else {
            processChunk(samples, sampleRate)
        }
    }

    private func processChunk(_ samples: [Float], _ sampleRate: Double) {
        lock.lock()
        let snap = snapshot
        measureCounter += 1
        let measureNow = snap.measurePartials && measureCounter % 4 == 0
        lock.unlock()
        let reading = tracker.pushNote(
            samples: samples,
            sampleRate: sampleRate,
            midi: snap.midi,
            f1Target: snap.f1Target,
            b: snap.b,
            overshootCents: snap.overshootCents,
            searchCents: snap.searchCents,
            tunings: snap.tunings,
            detectNote: snap.detectNote,
            measurePartials: measureNow,
            gainDB: snap.gainDB
        )
        onResult?(reading)
    }
}

@MainActor
@Observable
final class TunerSession {
    var selectedMidi = NotePitch.a4Midi
    var autoNote = true
    var autoAdvanceEnabled = false
    var advanceThreshold = 1.5
    var advanceHold = 1.2
    var advanceDirection = 1
    var strobeSensitivity = 1.0
    var micGainDB: Double = InputGain.defaultDB
    var permission: MicPermission = .unknown
    var isRunning = false
    var statusMessage: String?
    var reading = PitchReading.silent(target: 440)
    var mode: ListenMode = .tune
    var inTuneToken = 0
    private(set) var consensus: InharmonicityFit?

    private var advance = AutoAdvanceTracker()
    private var pendingMidi: Int?
    private var pendingCount = 0
    private var measureAccumulator = MeasurementAccumulator()
    private var piano = PianoDocument.makeNew(name: "My piano")
    private var wasInTune = false
    private let bridge = AnalysisBridge()
    private let audio = AudioCapture()

    var overshootCents: Double {
        guard piano.pitchRaiseEnabled else { return 0 }
        return PitchRaise.overshootCents(
            flatnessCents: piano.recordedFlatnessCents,
            userPercent: piano.overpullPercent
        )
    }

    var centsFromCurve: Double {
        reading.cents + overshootCents
    }

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Keys.autoNote) != nil {
            autoNote = defaults.bool(forKey: Keys.autoNote)
        }
        autoAdvanceEnabled = defaults.bool(forKey: Keys.advance)
        if defaults.object(forKey: Keys.threshold) != nil {
            advanceThreshold = defaults.double(forKey: Keys.threshold)
        }
        if defaults.object(forKey: Keys.hold) != nil {
            advanceHold = defaults.double(forKey: Keys.hold)
        }
        if defaults.object(forKey: Keys.direction) != nil {
            advanceDirection = defaults.integer(forKey: Keys.direction)
        }
        if defaults.object(forKey: Keys.sensitivity) != nil {
            strobeSensitivity = defaults.double(forKey: Keys.sensitivity)
        }
        if defaults.object(forKey: Keys.micGainDB) != nil {
            micGainDB = min(InputGain.maxDB, max(InputGain.minDB, defaults.double(forKey: Keys.micGainDB)))
        }
        syncAdvance()
        let bridge = self.bridge
        audio.onSamples = { samples, rate in
            bridge.submit(samples: samples, sampleRate: rate)
        }
        bridge.onResult = { [weak self] reading in
            Task { @MainActor in
                self?.apply(reading)
            }
        }
    }

    func use(piano: PianoDocument?) {
        guard let piano else { return }
        self.piano = piano
        pushSnapshot()
    }

    func prepare() async {
        if permission == .granted {
            startEngine()
            return
        }
        let granted = await AVAudioApplication.requestRecordPermission()
        permission = granted ? .granted : .denied
        if granted {
            startEngine()
        } else {
            statusMessage = "Microphone access is off. Enable it in Settings to tune."
        }
    }

    func startEngine() {
        do {
            try audio.start(initialGainDB: micGainDB)
            isRunning = true
            if permission == .granted {
                statusMessage = nil
            }
            UIApplication.shared.isIdleTimerDisabled = true
            pushSnapshot()
        } catch {
            isRunning = false
            statusMessage = error.localizedDescription
        }
    }

    func stopEngine() {
        audio.stop()
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func setMicGainDB(_ value: Double) {
        let clamped = min(InputGain.maxDB, max(InputGain.minDB, value))
        micGainDB = clamped
        audio.applyHardwareGain(gainDB: clamped)
        UserDefaults.standard.set(clamped, forKey: Keys.micGainDB)
        pushSnapshot()
    }

    func select(midi: Int) {
        let clamped = min(NotePitch.highestMidi, max(NotePitch.lowestMidi, midi))
        guard clamped != selectedMidi else { return }
        selectedMidi = clamped
        advance.reset()
        measureAccumulator.reset()
        consensus = nil
        pendingMidi = nil
        pendingCount = 0
        pushSnapshot()
    }

    func step(_ delta: Int) {
        select(midi: selectedMidi + delta)
    }

    func setMode(_ mode: ListenMode) {
        self.mode = mode
        if mode == .measure {
            measureAccumulator.reset()
            consensus = nil
        }
        pushSnapshot()
    }

    func keepMeasurement() -> InharmonicitySample? {
        guard let consensus else { return nil }
        return InharmonicitySample(
            midi: selectedMidi,
            b: consensus.b,
            f1: consensus.f1,
            residualCents: consensus.residualCents,
            partials: consensus.partials
        )
    }

    func recordFlatnessFromCurrentNote() -> Double? {
        guard reading.confidence > 0.3, reading.measuredFrequency > 0 else { return nil }
        let flatness = max(0, -centsFromCurve)
        return flatness
    }

    func persistPreferences() {
        let defaults = UserDefaults.standard
        syncAdvance()
        defaults.set(autoNote, forKey: Keys.autoNote)
        defaults.set(autoAdvanceEnabled, forKey: Keys.advance)
        defaults.set(advanceThreshold, forKey: Keys.threshold)
        defaults.set(advanceHold, forKey: Keys.hold)
        defaults.set(advanceDirection, forKey: Keys.direction)
        defaults.set(strobeSensitivity, forKey: Keys.sensitivity)
        defaults.set(micGainDB, forKey: Keys.micGainDB)
        audio.applyHardwareGain(gainDB: micGainDB)
        pushSnapshot()
    }

    private func apply(_ reading: PitchReading) {
        self.reading = reading

        // Auto-note switching uses NoteDetector's own confidence, completely independent
        // of whether the previously selected note had a peak.
        if autoNote && mode == .tune,
           let midi = reading.detectedMidi,
           reading.detectedConfidence >= 0.35,
           reading.rms >= 0.0008 {
            if midi == selectedMidi {
                pendingMidi = nil
                pendingCount = 0
            } else {
                if midi == pendingMidi {
                    pendingCount += 1
                } else {
                    pendingMidi = midi
                    pendingCount = 1
                }
                let strongOnset = reading.detectedConfidence >= 0.72 && reading.rms >= 0.002
                if pendingCount >= 2 || strongOnset {
                    select(midi: midi)
                }
            }
        } else if reading.rms < 0.0005 {
            pendingMidi = nil
            pendingCount = 0
        }

        if mode == .measure, let fit = reading.fit {
            measureAccumulator.add(fit)
            consensus = measureAccumulator.consensus
        }
        let steady = reading.isRefined && abs(reading.cents) <= advanceThreshold && reading.confidence >= 0.50
        if autoAdvanceEnabled && !autoNote && steady {
            let now = Date().timeIntervalSinceReferenceDate
            if advance.consume(cents: reading.cents, confidence: reading.confidence, now: now) {
                let next = selectedMidi + (advanceDirection >= 0 ? 1 : -1)
                if (NotePitch.lowestMidi...NotePitch.highestMidi).contains(next) {
                    select(midi: next)
                }
            }
        } else if !steady {
            advance.reset()
        }
        let inTune = reading.isRefined && reading.confidence > 0.40 && abs(reading.cents) < 0.5
        if inTune && !wasInTune {
            inTuneToken += 1
        }
        wasInTune = inTune
    }

    private func syncAdvance() {
        advance.thresholdCents = advanceThreshold
        advance.holdSeconds = advanceHold
    }

    private func pushSnapshot() {
        let tuning = piano.tuning(midi: selectedMidi)
        let f1 = tuning?.f1 ?? NotePitch.equalTemperament(midi: selectedMidi, reference: piano.referencePitch)
        let b = tuning?.b ?? Inharmonicity.defaultB(midi: selectedMidi)
        let search: Double = piano.pitchRaiseEnabled && piano.recordedFlatnessCents > 15 ? 140 : 90
        bridge.update(
            AnalysisSnapshot(
                midi: selectedMidi,
                f1Target: f1,
                b: b,
                overshootCents: overshootCents,
                searchCents: search,
                tunings: piano.curve,
                detectNote: autoNote && mode == .tune,
                measurePartials: mode == .measure,
                gainDB: micGainDB
            )
        )
    }

    private enum Keys {
        static let autoNote = "pinblock.autoNote"
        static let advance = "pinblock.autoAdvance"
        static let threshold = "pinblock.advanceThreshold"
        static let hold = "pinblock.advanceHold"
        static let direction = "pinblock.advanceDirection"
        static let sensitivity = "pinblock.strobeSensitivity"
        static let micGainDB = "pinblock.micGainDB"
    }
}
