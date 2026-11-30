//
//  BreathPacerApp.swift
//  Breath pacer with millisecond phase control and synthesized water cues.
//
//  SETUP (Xcode 16.3 or newer):
//  1. File > New > Project > iOS > App. Interface: SwiftUI. Language: Swift.
//  2. Delete the template's ContentView.swift.
//  3. Replace the whole contents of the template's "...App.swift" file with this file.
//  4. Target > Signing & Capabilities > + Capability > Background Modes,
//     then tick "Audio, AirPlay, and Picture in Picture".
//  5. Plug in the iPhone, pick it as the run destination, press Run.
//

import SwiftUI
import AVFoundation
import Charts

// MARK: - Synth (runs on the audio thread, sample accurate)

nonisolated final class BreathSynth: @unchecked Sendable {

    // Parameters written by the UI. Durations are picked up at the start of each phase.
    var inhaleMs = 4000.0
    var holdInMs = 0.0
    var exhaleMs = 6000.0
    var holdOutMs = 0.0
    var stretchPerCycleMs = 0.0     // added to the whole cycle after every breath
    var maxStretch = 0.5            // cap, as a fraction of the starting cycle
    var sessionLimitSec = 0.0       // 0 = no limit
    var volume: Float = 0.8
    var bubbleLevel: Float = 0.8
    var muffle: Float = 0          // 0 = open air, 1 = deep under water
    var droneLevel: Float = 0.4
    var cuesOn = true
    var sampleRate = 48000.0

    // State read by the UI.
    private(set) var running = false
    private(set) var finished = false
    private(set) var phase = 0          // 0 inhale, 1 hold in, 2 exhale, 3 hold out
    private(set) var phaseLen = 1.0     // samples
    private(set) var phasePos = 0.0     // samples
    private(set) var cycles = 0
    private(set) var elapsed = 0.0      // samples
    private(set) var scale = 1.0

    // DSP state.
    private var rng: UInt32 = 0x1234ABCD
    private var airG: Float = 0
    private var waterG: Float = 0
    private var bubG: Float = 0
    private var volS: Float = 0
    private var airFc: Float = 500
    private var svfLow: Float = 0
    private var svfBand: Float = 0
    private var lp1: Float = 0
    private var lp2: Float = 0
    private var lpA: Float = 0.02
    private var hp: Float = 0
    private var lfo: Float = 0
    private var splashEnv: Float = 0
    private var splashAtk: Float = 0
    private var plungeAtk: Float = 0
    private var fizzG: Float = 0
    private var fade: Float = 0
    private var mufS: Float = 0
    private var uw1: Float = 0
    private var uw2: Float = 0
    private var plungeEnv: Float = 0
    private var plungePhase: Float = 0
    private var plungeFreq: Float = 85
    private var bPhase = [Float](repeating: 0, count: 8)
    private var bFreq = [Float](repeating: 0, count: 8)
    private var bRise = [Float](repeating: 1, count: 8)
    private var bAmp = [Float](repeating: 0, count: 8)
    private var bDecay = [Float](repeating: 0, count: 8)
    private var nextVoice = 0

    func makeNode(format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            self.render(Int(frameCount), abl)
            return noErr
        }
    }

    func start() {
        running = false
        finished = false
        phase = 0
        cycles = 0
        elapsed = 0
        scale = 1
        phasePos = 0
        phaseLen = duration(0)
        splashEnv = cuesOn ? 1 : 0
        splashAtk = 1
        running = true
    }

    func stop() {
        running = false
    }

    private func duration(_ p: Int) -> Double {
        let ms: Double
        switch p {
        case 0: ms = inhaleMs
        case 1: ms = holdInMs
        case 2: ms = exhaleMs
        default: ms = holdOutMs
        }
        return ms * scale * sampleRate / 1000.0
    }

    private func advance() {
        let previous = phase
        var tries = 0
        repeat {
            phase = (phase + 1) % 4
            if phase == 0 {
                cycles += 1
                let base = inhaleMs + holdInMs + exhaleMs + holdOutMs
                if base > 0 {
                    scale = 1 + min(Double(cycles) * stretchPerCycleMs / base, maxStretch)
                }
                if sessionLimitSec > 0 && elapsed >= sessionLimitSec * sampleRate {
                    finished = true
                    running = false
                }
            }
            phaseLen = duration(phase)
            tries += 1
        } while phaseLen < 1 && tries < 4
        phasePos = 0
        if cuesOn && running {
            if phase == 0 {
                splashEnv = 1                       // surfacing
                splashAtk = 1
            } else if previous == 0 {
                plungeEnv = 1                       // going under
                plungeAtk = 1
                plungePhase = 0
                plungeFreq = 220
            }
        }
    }

    @inline(__always) private func rand01() -> Float {
        rng ^= rng << 13
        rng ^= rng >> 17
        rng ^= rng << 5
        return Float(rng >> 8) / 16777216.0
    }

    private func nextSample() -> Float {
        let sr = Float(sampleRate)
        let twoPi = 2 * Float.pi
        let p: Float = running ? Float(phasePos / max(phaseLen, 1)) : 0

        // Targets. The wave uses a raised-cosine envelope, so it eases in and out
        // and is silent at both ends of the phase.
        var airT: Float = 0
        var waterT: Float = 0
        var bubT: Float = 0
        var fizzT: Float = 0
        var cut: Float = 180
        if running {
            switch phase {
            case 0:
                // Wave coming in: swells late, brightens as it arrives.
                let w = powf(p, 1.4)
                airT = 0.5 - 0.5 * cos(twoPi * w)
                airFc = 300 + 1200 * (0.5 - 0.5 * cos(Float.pi * p))
                waterT = droneLevel * 0.35
            case 2:
                // Wave pulled away: peaks early, darkens and fizzes out, with the
                // underwater layer and bubbles underneath.
                let w = powf(p, 0.7)
                let h = 0.5 - 0.5 * cos(twoPi * w)
                airT = h * 0.85
                airFc = 1400 - 1150 * (0.5 - 0.5 * cos(Float.pi * p))
                fizzT = h * (1 - p) * 0.12
                waterT = 0.45 * h + droneLevel * 0.5
                bubT = bubbleLevel * 0.6 * h
                cut = 420
            default:
                waterT = droneLevel * 0.7
            }
        }
        let k = 1 / (0.03 * sr)
        let kSlow = 1 / (0.15 * sr)
        airG += (airT - airG) * k
        fizzG += (fizzT - fizzG) * k
        waterG += (waterT - waterG) * kSlow
        bubG += (bubT - bubG) * kSlow
        lpA += ((twoPi * cut / sr) - lpA) * kSlow
        fade += ((running ? 1 : 0) - fade) / (0.4 * sr)

        let white = rand01() * 2 - 1

        // Wave wash: broad filtered noise whose brightness follows the wave.
        let f = twoPi * airFc / sr
        svfLow += f * svfBand
        let high = white - svfLow - 1.0 * svfBand
        svfBand += f * high
        var out = (svfLow * 1.4 + svfBand * 0.5) * airG

        // Foam fizz as the wave drains back.
        hp += 0.25 * (white - hp)
        out += (white - hp) * fizzG

        // Under water: muffled rumble with slow movement.
        lp1 += lpA * (white - lp1)
        lp2 += lpA * (lp1 - lp2)
        lfo += twoPi * 0.23 / sr
        if lfo > twoPi { lfo -= twoPi }
        out += lp2 * 6 * (0.8 + 0.2 * sin(lfo)) * waterG

        // Bubbles, only while exhaling.
        if running && phase == 2 {
            let rate = 22 * (1 - 0.55 * p) + 3
            if rand01() < rate / sr {
                let v = nextVoice
                nextVoice = (nextVoice + 1) % 8
                let r = rand01()
                let dur = 0.025 + 0.07 * rand01()
                bFreq[v] = 320 + r * r * 1500
                bRise[v] = 1 + 0.7 / (dur * sr)
                bDecay[v] = 1 - 3 / (dur * sr)
                bAmp[v] = 0.12 + 0.25 * rand01()
                bPhase[v] = 0
            }
        }
        var bub: Float = 0
        for v in 0..<8 where bAmp[v] > 0.0005 {
            bPhase[v] += twoPi * bFreq[v] / sr
            if bPhase[v] > twoPi { bPhase[v] -= twoPi }
            bFreq[v] *= bRise[v]
            bAmp[v] *= bDecay[v]
            bub += sin(bPhase[v]) * bAmp[v]
        }
        out += bub * bubG

        // Soft surfacing cue (eased attack, slow decay).
        if splashEnv > 0.0005 {
            out += (white - hp) * splashEnv * (1 - splashAtk) * 0.16
            splashEnv *= 1 - 1 / (0.25 * sr)
            splashAtk *= 1 - 1 / (0.04 * sr)
        }

        // Dive thump.
        if plungeEnv > 0.0005 {
            plungePhase += twoPi * plungeFreq / sr
            if plungePhase > twoPi { plungePhase -= twoPi }
            plungeFreq += (85 - plungeFreq) / (0.08 * sr)
            out += sin(plungePhase) * plungeEnv * (1 - plungeAtk) * 0.35
            plungeEnv *= 1 - 1 / (0.3 * sr)
            plungeAtk *= 1 - 1 / (0.04 * sr)
        }

        if running {
            phasePos += 1
            elapsed += 1
            if phasePos >= phaseLen { advance() }
        }
        // Underwater: a smooth low-pass over the whole mix, with gain made up for what it removes.
        mufS += (muffle - mufS) * kSlow
        let aU = 1 - expf(-twoPi * 9000 * powf(0.033, mufS) / sr)
        uw1 += aU * (out - uw1)
        uw2 += aU * (uw1 - uw2)
        return uw2 * (1 + 1.5 * mufS) * fade
    }

    private func render(_ n: Int, _ abl: UnsafeMutableAudioBufferListPointer) {
        guard abl.count > 0, let first = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        for i in 0..<n {
            volS += (volume - volS) * 0.002
            let s = nextSample() * volS
            first[i] = max(-1, min(1, s))
        }
        if abl.count > 1 {
            for b in 1..<abl.count {
                if let dst = abl[b].mData {
                    memcpy(dst, first, n * MemoryLayout<Float>.size)
                }
            }
        }
    }
}

// MARK: - Session log

struct SessionRecord: Codable, Identifiable {
    var id = UUID()
    var date: Date
    var durationSec: Double
    var breaths: Int
    var inhaleMs: Double
    var holdInMs: Double
    var exhaleMs: Double
    var holdOutMs: Double
    var endScale: Double

    var startCycleMs: Double { inhaleMs + holdInMs + exhaleMs + holdOutMs }
    var endCycleMs: Double { startCycleMs * endScale }
    var avgBpm: Double { durationSec > 0 ? Double(breaths) / (durationSec / 60) : 0 }
}

@MainActor
final class SessionLog: ObservableObject {
    @Published var records: [SessionRecord] = []
    private let key = "sessionLog"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([SessionRecord].self, from: data) {
            records = decoded
        }
    }

    func add(_ r: SessionRecord) {
        records.append(r)
        save()
    }

    func delete(_ r: SessionRecord) {
        records.removeAll { $0.id == r.id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

// MARK: - Player (settings + audio engine)

@MainActor
final class Player: ObservableObject {
    let synth = BreathSynth()
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var timer: Timer?
    var onFinish: ((SessionRecord) -> Void)?

    @Published var inhaleMs: Double { didSet { sync() } }
    @Published var holdInMs: Double { didSet { sync() } }
    @Published var exhaleMs: Double { didSet { sync() } }
    @Published var holdOutMs: Double { didSet { sync() } }
    @Published var stretchMs: Double { didSet { sync() } }
    @Published var maxStretchPct: Double { didSet { sync() } }
    @Published var sessionMin: Double { didSet { sync() } }
    @Published var volume: Float { didSet { sync() } }
    @Published var bubbleLevel: Float { didSet { sync() } }
    @Published var muffle: Float { didSet { sync() } }
    @Published var droneLevel: Float { didSet { sync() } }
    @Published var cuesOn: Bool { didSet { sync() } }
    @Published var baselineBpm: Double { didSet { sync() } }

    @Published var isRunning = false
    @Published var phase = 0
    @Published var progress = 0.0
    @Published var remainingMs = 0.0
    @Published var breaths = 0
    @Published var elapsedSec = 0.0
    @Published var currentCycleMs = 0.0
    @Published var errorText: String?

    init() {
        let d = UserDefaults.standard
        inhaleMs = d.object(forKey: "inhaleMs") as? Double ?? 4000
        holdInMs = d.object(forKey: "holdInMs") as? Double ?? 0
        exhaleMs = d.object(forKey: "exhaleMs") as? Double ?? 6000
        holdOutMs = d.object(forKey: "holdOutMs") as? Double ?? 0
        stretchMs = d.object(forKey: "stretchMs") as? Double ?? 0
        maxStretchPct = d.object(forKey: "maxStretchPct") as? Double ?? 50
        sessionMin = d.object(forKey: "sessionMin") as? Double ?? 10
        volume = d.object(forKey: "volume") as? Float ?? 0.8
        bubbleLevel = d.object(forKey: "bubbleLevel") as? Float ?? 0.8
        muffle = d.object(forKey: "muffle") as? Float ?? 0.4
        droneLevel = d.object(forKey: "droneLevel") as? Float ?? 0.4
        cuesOn = d.object(forKey: "cuesOn") as? Bool ?? true
        baselineBpm = d.object(forKey: "baselineBpm") as? Double ?? 0
        if !d.bool(forKey: "migratedV2") {
            bubbleLevel = 0
            d.set(true, forKey: "migratedV2")
        }
        sync()

        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resumeEngine() }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in
                if raw == AVAudioSession.InterruptionType.ended.rawValue { self?.resumeEngine() }
            }
        }
    }

    var baseCycleMs: Double {
        max(200, inhaleMs) + max(0, holdInMs) + max(200, exhaleMs) + max(0, holdOutMs)
    }

    private func sync() {
        synth.inhaleMs = max(200, inhaleMs)
        synth.holdInMs = max(0, holdInMs)
        synth.exhaleMs = max(200, exhaleMs)
        synth.holdOutMs = max(0, holdOutMs)
        synth.stretchPerCycleMs = max(0, stretchMs)
        synth.maxStretch = max(0, maxStretchPct) / 100
        synth.sessionLimitSec = max(0, sessionMin) * 60
        synth.volume = volume
        synth.bubbleLevel = 0   // bubbles replaced by the underwater control
        synth.muffle = muffle
        synth.droneLevel = droneLevel
        synth.cuesOn = false   // turn cues removed: the wave itself marks the turn

        let d = UserDefaults.standard
        d.set(inhaleMs, forKey: "inhaleMs")
        d.set(holdInMs, forKey: "holdInMs")
        d.set(exhaleMs, forKey: "exhaleMs")
        d.set(holdOutMs, forKey: "holdOutMs")
        d.set(stretchMs, forKey: "stretchMs")
        d.set(maxStretchPct, forKey: "maxStretchPct")
        d.set(sessionMin, forKey: "sessionMin")
        d.set(volume, forKey: "volume")
        d.set(bubbleLevel, forKey: "bubbleLevel")
        d.set(muffle, forKey: "muffle")
        d.set(droneLevel, forKey: "droneLevel")
        d.set(cuesOn, forKey: "cuesOn")
        d.set(baselineBpm, forKey: "baselineBpm")
    }

    func start() {
        do {
            let session = AVAudioSession.sharedInstance()
            // .mixWithOthers keeps music from other apps playing underneath the cues.
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if source == nil {
                let sr = session.sampleRate > 0 ? session.sampleRate : 48000
                synth.sampleRate = sr
                guard let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2) else { return }
                let node = synth.makeNode(format: format)
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: format)
                source = node
            }
            if !engine.isRunning { try engine.start() }
            synth.start()
            isRunning = true
            errorText = nil
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            tick()
        } catch {
            errorText = error.localizedDescription
        }
    }

    func stop() {
        guard isRunning else { return }
        synth.stop()
        isRunning = false
        timer?.invalidate()
        timer = nil

        let seconds = synth.elapsed / synth.sampleRate
        if synth.cycles >= 1 {
            let record = SessionRecord(
                date: Date(),
                durationSec: seconds,
                breaths: synth.cycles,
                inhaleMs: synth.inhaleMs,
                holdInMs: synth.holdInMs,
                exhaleMs: synth.exhaleMs,
                holdOutMs: synth.holdOutMs,
                endScale: synth.scale
            )
            onFinish?(record)
        }

        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if !self.isRunning {
                self.engine.stop()
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    /// Makes a finished session's ending pace the new starting pattern.
    func adopt(_ r: SessionRecord) {
        inhaleMs = (r.inhaleMs * r.endScale).rounded()
        holdInMs = (r.holdInMs * r.endScale).rounded()
        exhaleMs = (r.exhaleMs * r.endScale).rounded()
        holdOutMs = (r.holdOutMs * r.endScale).rounded()
    }

    private func resumeEngine() {
        guard isRunning else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        if !engine.isRunning { try? engine.start() }
    }

    private func tick() {
        if synth.finished && isRunning {
            stop()
            return
        }
        phase = synth.phase
        let len = max(synth.phaseLen, 1)
        progress = min(1, synth.phasePos / len)
        remainingMs = max(0, (len - synth.phasePos) / synth.sampleRate * 1000)
        breaths = synth.cycles
        elapsedSec = synth.elapsed / synth.sampleRate
        currentCycleMs = baseCycleMs * synth.scale
    }
}

// MARK: - Microphone breath measurement

struct BreathResult {
    var breaths: Int
    var periodMs: Double
    var exhaleMs: Double
    var inhaleMs: Double
    var holdFullMs: Double
    var holdEmptyMs: Double
    var bpm: Double { periodMs > 0 ? 60000 / periodMs : 0 }
}

/// Listens to the microphone and keeps a smoothed loudness envelope.
/// Air moving across the mic shows up as a burst, for exhales and inhales alike.
/// The first burst is taken as an exhale and they alternate from there.
nonisolated final class BreathMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private var env: [Float] = []
    private var smooth: Float = 0
    private var primed = false
    private var acc: Float = 0
    private var accN = 0
    private var hop = 512.0 / 48000.0
    private var tapInstalled = false

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker])
        try session.setActive(true)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "BreathMeter", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input available."])
        }
        lock.lock()
        env.removeAll()
        smooth = 0
        primed = false
        acc = 0
        accN = 0
        hop = 512.0 / format.sampleRate
        lock.unlock()
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            self.process(buffer)
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
    }

    func stop() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
    }

    func snapshot() -> (env: [Float], hop: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (env, hop)
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        lock.lock()
        for j in 0..<n {
            let v = ch[j]
            acc += v * v
            accN += 1
            if accN == 512 {
                let rms = (acc / 512).squareRoot()
                if !primed { smooth = rms; primed = true }
                smooth += (rms - smooth) * 0.3
                env.append(smooth)
                acc = 0
                accN = 0
            }
        }
        lock.unlock()
    }

    static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        guard !s.isEmpty else { return 0 }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    private static func split(_ env: [Float], _ a: Int, _ b: Int, _ edge: Int, _ out: inout [(start: Int, end: Int)]) {
        if b - a > 2 * edge + 2 {
            var lo = a + edge
            for i in (a + edge)..<(b - edge) where env[i] < env[lo] { lo = i }
            let leftMax = env[a..<lo].max() ?? 0
            let rightMax = env[lo..<b].max() ?? 0
            if env[lo] < 0.35 * min(leftMax, rightMax) {
                split(env, a, lo, edge, &out)
                split(env, lo, b, edge, &out)
                return
            }
        }
        out.append((start: a, end: b))
    }

    /// Finds bursts of airflow. `open` is true while the last burst is still going.
    static func bursts(_ env: [Float], hop: Double) -> (segs: [(start: Int, end: Int)], open: Bool) {
        let skip = Int(0.1 / hop)
        guard env.count > Int(1.5 / hop) else { return ([], false) }
        let sorted = env[skip...].sorted()
        let preEnd = min(env.count, skip + Int(0.4 / hop))
        let pre = env[skip..<preEnd].sorted()
        let preMedian = pre[pre.count / 2]
        // Noise floor: the quiet moment before the first breath, or the quietest 3 percent.
        let floorLevel = max(min(sorted[Int(Double(sorted.count) * 0.03)], preMedian), 1e-5)
        let peak = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.97))]
        guard peak > floorLevel * 4, peak > 0.001 else { return ([], false) }
        let on = floorLevel * 3
        let off = floorLevel * 2

        var raw: [(start: Int, end: Int)] = []
        var start = -1
        for (i, v) in env.enumerated() {
            if i < skip { continue }
            if start < 0 {
                if v > on { start = i }
            } else if v < off {
                raw.append((start: start, end: i))
                start = -1
            }
        }
        let open = start >= 0
        if open { raw.append((start: start, end: env.count)) }

        var merged: [(start: Int, end: Int)] = []
        let maxGap = Int(0.08 / hop)
        for seg in raw {
            if let last = merged.last, seg.start - last.end < maxGap {
                merged[merged.count - 1].end = seg.end
            } else {
                merged.append(seg)
            }
        }
        // A breath out running straight into a breath in shows as a deep dip: split there.
        var pieces: [(start: Int, end: Int)] = []
        let edge = Int(0.3 / hop)
        for seg in merged { split(env, seg.start, seg.end, edge, &pieces) }
        var kept: [(start: Int, end: Int)] = []
        for (i, seg) in pieces.enumerated() {
            let longEnough = Double(seg.end - seg.start) * hop >= 0.3
            if longEnough || (open && i == pieces.count - 1) { kept.append(seg) }
        }
        return (kept, open)
    }

    /// Timing from alternating bursts: out, in, out, in. Needs two full breaths plus one more exhale.
    static func analyze(_ env: [Float], hop: Double) -> BreathResult? {
        let found = bursts(env, hop: hop)
        let segs = found.open ? Array(found.segs.dropLast()) : found.segs
        guard segs.count >= 5 else { return nil }
        func ms(_ n: Int) -> Double { Double(n) * hop * 1000 }

        var periods: [Double] = []
        var outs: [Double] = []
        var ins: [Double] = []
        var emptyGaps: [Double] = []
        var fullGaps: [Double] = []
        for k in segs.indices {
            let d = ms(segs[k].end - segs[k].start)
            if k % 2 == 0 { outs.append(d) } else { ins.append(d) }
            if k >= 2 && k % 2 == 0 { periods.append(ms(segs[k].start - segs[k - 2].start)) }
            if k + 1 < segs.count {
                let gap = ms(segs[k + 1].start - segs[k].end)
                if k % 2 == 0 { emptyGaps.append(gap) } else { fullGaps.append(gap) }
            }
        }
        let period = median(periods)
        var exhale = median(outs)
        var inhale = median(ins)
        var holdEmpty = median(emptyGaps)
        var holdFull = median(fullGaps)
        // A pause under 300 ms is just the turn of the breath, not a hold.
        if holdEmpty < 300 { exhale += holdEmpty; holdEmpty = 0 }
        if holdFull < 300 { inhale += holdFull; holdFull = 0 }
        guard period >= 1500, period <= 90000 else { return nil }
        return BreathResult(breaths: (segs.count + 1) / 2, periodMs: period, exhaleMs: exhale,
                            inhaleMs: inhale, holdFullMs: holdFull, holdEmptyMs: holdEmpty)
    }
}

// MARK: - Night theme

enum Night {
    static let bg0 = Color(red: 0.050, green: 0.035, blue: 0.030)
    static let bg1 = Color(red: 0.095, green: 0.060, blue: 0.050)
    static let card = Color(red: 0.125, green: 0.085, blue: 0.070)
    static let line = Color(red: 0.24, green: 0.17, blue: 0.14)
    static let text = Color(red: 0.96, green: 0.89, blue: 0.80)
    static let dim = Color(red: 0.62, green: 0.52, blue: 0.44)
    static let amber = Color(red: 1.0, green: 0.70, blue: 0.36)
    static let ember = Color(red: 1.0, green: 0.48, blue: 0.28)

    static var backdrop: some View {
        LinearGradient(colors: [bg0, bg1], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
    }
}

struct Card<Content: View>: View {
    let title: String?
    let footer: String?
    let content: Content

    init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                Text(title.uppercased())
                    .font(.caption.weight(.semibold))
                    .tracking(2.5)
                    .foregroundStyle(Night.dim)
            }
            content
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(Night.dim)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22).fill(Night.card))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(Night.line.opacity(0.6), lineWidth: 1))
    }
}

/// Toggle drawn as one of the icon's glowing dots sliding along a track.
struct DotToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label.foregroundStyle(Night.text)
            Spacer()
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? Night.amber.opacity(0.22) : Night.line)
                    .frame(width: 52, height: 30)
                Circle()
                    .fill(configuration.isOn ? Night.amber : Night.dim)
                    .frame(width: 22, height: 22)
                    .padding(4)
                    .shadow(color: configuration.isOn ? Night.amber.opacity(0.9) : .clear, radius: 7)
            }
            .animation(.easeInOut(duration: 0.25), value: configuration.isOn)
            .contentShape(Rectangle())
            .onTapGesture { configuration.isOn.toggle() }
        }
    }
}

/// Slider with a glowing dot for a knob.
struct GlowSlider: View {
    @Binding var value: Float

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 40)
            let x = CGFloat(value) * (w - 24) + 12
            ZStack(alignment: .leading) {
                Capsule().fill(Night.line).frame(height: 4)
                Capsule()
                    .fill(LinearGradient(colors: [Night.ember, Night.amber], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(4, x), height: 4)
                Circle()
                    .fill(Night.text)
                    .frame(width: 20, height: 20)
                    .shadow(color: Night.amber.opacity(0.9), radius: 8)
                    .offset(x: x - 10)
            }
            .frame(height: 32)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { g in
                    value = Float(min(1, max(0, (g.location.x - 12) / (w - 24))))
                }
            )
        }
        .frame(height: 32)
    }
}

struct RoundGlyph: View {
    let name: String
    var body: some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(Night.amber)
            .frame(width: 32, height: 32)
            .background(Circle().fill(Night.amber.opacity(0.14)))
    }
}

struct MsRow: View {
    let title: String
    @Binding var value: Double
    let step: Double
    let minValue: Double

    var body: some View {
        HStack(spacing: 10) {
            Text(title).foregroundStyle(Night.text)
            Spacer()
            Button { value = max(minValue, value - step) } label: { RoundGlyph(name: "minus") }
                .buttonStyle(.plain)
            TextField("0", value: $value, format: .number.grouping(.never))
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .foregroundStyle(Night.amber)
                .frame(width: 62)
            Text("ms").font(.footnote).foregroundStyle(Night.dim)
            Button { value = min(120000, value + step) } label: { RoundGlyph(name: "plus") }
                .buttonStyle(.plain)
        }
    }
}

struct StepRow: View {
    let title: String
    let display: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        HStack(spacing: 10) {
            Text(title).foregroundStyle(Night.text)
            Spacer()
            Button { value = max(range.lowerBound, value - step) } label: { RoundGlyph(name: "minus") }
                .buttonStyle(.plain)
            Text(display)
                .monospacedDigit()
                .foregroundStyle(Night.amber)
                .frame(minWidth: 78)
            Button { value = min(range.upperBound, value + step) } label: { RoundGlyph(name: "plus") }
                .buttonStyle(.plain)
        }
    }
}

struct LevelRow: View {
    let title: String
    @Binding var value: Float

    var body: some View {
        HStack(spacing: 12) {
            Text(title).foregroundStyle(Night.text).frame(width: 96, alignment: .leading)
            GlowSlider(value: $value)
        }
    }
}

// MARK: - Wave particles

/// Particles that drift in with the inhale and are drawn back with the exhale.
/// Motion is velocity based and wraps around, so there is no "full" or "empty" state.
final class ParticleField {
    struct Particle {
        var x: Double
        var y: Double
        var z: Double
        var r: Double
        var w: Double
    }
    var particles: [Particle] = []
    var velocity = 0.0      // screen heights per second, negative = coming in
    var tint = 0.0          // 0 = incoming, 1 = receding
    private var last: Date?

    init() {
        for _ in 0..<170 {
            particles.append(Particle(x: .random(in: 0...1), y: .random(in: 0...1),
                                      z: .random(in: 0.25...1), r: .random(in: 0.7...2.4),
                                      w: .random(in: 0...6.28)))
        }
    }

    func step(now: Date, running: Bool, phase: Int, progress: Double, phaseSec: Double) {
        let dt = min(0.1, max(0, now.timeIntervalSince(last ?? now)))
        last = now
        var v = 0.0
        if running && phaseSec > 0.05 {
            // Sine-eased speed; every phase covers the same distance however long it lasts.
            let shape = (Double.pi / 2) * sin(Double.pi * progress) / phaseSec
            if phase == 0 { v = -0.4 * shape }
            if phase == 2 { v = 0.4 * shape }
        }
        velocity = v
        if running && (phase == 0 || phase == 2) {
            let target = phase == 2 ? 1.0 : 0.0
            tint += (target - tint) * min(1, dt * 2)
        }
        for i in particles.indices {
            particles[i].y += v * dt * particles[i].z
            particles[i].x += 0.006 * dt * particles[i].z
            particles[i].w += dt * (0.5 + particles[i].z)
            particles[i].y -= floor(particles[i].y)
            particles[i].x -= floor(particles[i].x)
        }
    }
}

struct WaveField: View {
    let synth: BreathSynth
    @State private var field = ParticleField()

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, size in
                let len = max(synth.phaseLen, 1)
                field.step(now: timeline.date,
                           running: synth.running,
                           phase: synth.phase,
                           progress: min(1, synth.phasePos / len),
                           phaseSec: len / synth.sampleRate)
                // Warm cream coming in, ember amber going out: no blue light at night.
                let t = field.tint
                let color = Color(red: 1.0, green: 0.90 - 0.24 * t, blue: 0.74 - 0.40 * t)
                let streak = abs(field.velocity) * Double(size.height) * 0.16
                for p in field.particles {
                    let x = p.x * Double(size.width) + sin(p.w) * 5 * p.z
                    let y = p.y * Double(size.height)
                    let h = p.r * 2 + streak * p.z
                    let rect = CGRect(x: x - p.r, y: y - h / 2, width: p.r * 2, height: h)
                    context.fill(Path(roundedRect: rect, cornerRadius: p.r),
                                 with: .color(color.opacity(0.14 + 0.55 * p.z)))
                }
            }
        }
        .background(
            LinearGradient(colors: [Color(red: 0.045, green: 0.030, blue: 0.060),
                                    Color(red: 0.100, green: 0.050, blue: 0.085),
                                    Color(red: 0.200, green: 0.085, blue: 0.070)],
                           startPoint: .top, endPoint: .bottom)
        )
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(Night.line.opacity(0.6), lineWidth: 1))
    }
}

// MARK: - UI

@main
struct BreathPacerApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

struct RootView: View {
    @StateObject private var player = Player()
    @StateObject private var log = SessionLog()

    var body: some View {
        TabView {
            BreatheView()
                .toolbarBackground(Night.bg1, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
                .tabItem { Label("Breathe", systemImage: "water.waves") }
            LogView()
                .toolbarBackground(Night.bg1, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
                .tabItem { Label("Progress", systemImage: "chart.line.uptrend.xyaxis") }
        }
        .tint(Night.amber)
        .fontDesign(.rounded)
        .environmentObject(player)
        .environmentObject(log)
        .preferredColorScheme(.dark)
        .onAppear {
            player.onFinish = { record in log.add(record) }
        }
    }
}

func clock(_ seconds: Double) -> String {
    let s = Int(seconds)
    return String(format: "%d:%02d", s / 60, s % 60)
}

struct BreatheView: View {
    @EnvironmentObject var player: Player
    @State private var step = 100.0
    @State private var showMeasure = false

    private let names = ["Inhale", "Hold", "Exhale", "Hold"]
    private let steps: [Double] = [1, 10, 100, 1000]

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("MAWJ")
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .tracking(8)
                    .foregroundStyle(Night.amber)
                    .padding(.top, 6)

                ZStack {
                    WaveField(synth: player.synth)
                    VStack(spacing: 4) {
                        Text(player.isRunning ? names[player.phase] : "Ready")
                            .font(.system(.title, design: .rounded).weight(.medium))
                            .foregroundStyle(Night.text)
                        if player.isRunning {
                            Text("\(Int(player.remainingMs)) ms")
                                .font(.callout)
                                .monospacedDigit()
                                .foregroundStyle(Night.text.opacity(0.7))
                        }
                    }
                    .shadow(color: .black.opacity(0.7), radius: 8)
                }
                .frame(height: 300)

                if player.isRunning {
                    Text("\(clock(player.elapsedSec))  ·  \(player.breaths) breaths  ·  \(String(format: "%.2f", 60000 / max(player.currentCycleMs, 1))) per min")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(Night.dim)
                }

                Button {
                    if player.isRunning { player.stop() } else { player.start() }
                } label: {
                    Text(player.isRunning ? "Stop" : "Start")
                        .font(.headline)
                        .foregroundStyle(player.isRunning ? Night.amber : Night.bg0)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .background(
                            Capsule().fill(
                                player.isRunning
                                    ? LinearGradient(colors: [Night.amber.opacity(0.14), Night.amber.opacity(0.14)], startPoint: .leading, endPoint: .trailing)
                                    : LinearGradient(colors: [Night.ember, Night.amber], startPoint: .leading, endPoint: .trailing)
                            )
                        )
                        .shadow(color: Night.ember.opacity(player.isRunning ? 0 : 0.45), radius: 14)
                }
                .buttonStyle(.plain)

                if let error = player.errorText {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }

                Card("Measure", footer: "Breathe onto the microphone to find your baseline, or to set a pace without touching the dials.") {
                    if player.baselineBpm > 0 {
                        HStack {
                            Text("Baseline").foregroundStyle(Night.dim)
                            Spacer()
                            Text(String(format: "%.1f per min", player.baselineBpm))
                                .monospacedDigit()
                                .foregroundStyle(Night.text)
                        }
                    }
                    Button { showMeasure = true } label: {
                        Label("Measure with the microphone", systemImage: "mic.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Night.amber)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Capsule().fill(Night.amber.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }

                Card("Pattern", footer: "Changes made while running apply from the next phase.") {
                    HStack(spacing: 8) {
                        ForEach(steps, id: \.self) { s in
                            Button { step = s } label: {
                                Text(s >= 1000 ? "1 s" : "\(Int(s)) ms")
                                    .font(.footnote.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .foregroundStyle(step == s ? Night.amber : Night.dim)
                                    .background(Capsule().fill(step == s ? Night.amber.opacity(0.2) : Night.line.opacity(0.5)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    MsRow(title: "Inhale", value: $player.inhaleMs, step: step, minValue: 200)
                    MsRow(title: "Hold full", value: $player.holdInMs, step: step, minValue: 0)
                    MsRow(title: "Exhale", value: $player.exhaleMs, step: step, minValue: 200)
                    MsRow(title: "Hold empty", value: $player.holdOutMs, step: step, minValue: 0)
                    HStack {
                        Text("Cycle").foregroundStyle(Night.dim)
                        Spacer()
                        Text("\(Int(player.baseCycleMs)) ms  ·  \(String(format: "%.2f", 60000 / player.baseCycleMs)) per min")
                            .monospacedDigit()
                            .foregroundStyle(Night.text)
                    }
                    .font(.footnote)
                }

                Card("Gradual slowdown", footer: "Each breath gets this many ms longer, spread across all phases, until the cap. A timed session ends after the breath in progress.") {
                    MsRow(title: "Add per breath", value: $player.stretchMs, step: step, minValue: 0)
                    StepRow(title: "Cap", display: "+\(Int(player.maxStretchPct))%",
                            value: $player.maxStretchPct, range: 0...300, step: 5)
                    StepRow(title: "Session", display: player.sessionMin > 0 ? "\(Int(player.sessionMin)) min" : "no limit",
                            value: $player.sessionMin, range: 0...120, step: 1)
                }

                Card("Sound", footer: "Volume sets all of MAWJ against your music or a call. Sea bed is the constant low room tone of the sea. Underwater muffles everything, from open air on the left to deep under water on the right.") {
                    LevelRow(title: "Volume", value: $player.volume)
                    LevelRow(title: "Sea bed", value: $player.droneLevel)
                    LevelRow(title: "Underwater", value: $player.muffle)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Night.backdrop)
        .sheet(isPresented: $showMeasure) {
            MeasureView().environmentObject(player)
        }
    }
}

struct MeasureView: View {
    @EnvironmentObject var player: Player
    @Environment(\.dismiss) private var dismiss
    @State private var meter = BreathMeter()
    @State private var recording = false
    @State private var level: Float = 0
    @State private var peak: Float = 0.01
    @State private var detected = 0
    @State private var heard = "Waiting for your first exhale"
    @State private var elapsed = 0.0
    @State private var result: BreathResult?
    @State private var message: String?
    private let ticker = Timer.publish(every: 0.15, on: .main, in: .common).autoconnect()
    private let limitSec = 90.0

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("MEASURE")
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .tracking(8)
                    .foregroundStyle(Night.amber)
                    .padding(.top, 22)

                Card(footer: "Hold the phone upside down and breathe directly into the microphone, in and out. Start with an exhale. Even a soft breath registers, because the air itself moves the mic. Five or more breaths gives a steadier reading.") {
                    HStack(spacing: 6) {
                        ForEach(0..<14, id: \.self) { i in
                            let lit = recording && Float(i) / 14 < level / max(peak, 0.01)
                            Circle()
                                .fill(lit ? Night.amber : Night.line)
                                .frame(maxWidth: .infinity)
                                .aspectRatio(1, contentMode: .fit)
                                .shadow(color: lit ? Night.amber.opacity(0.8) : .clear, radius: 5)
                        }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(recording ? heard : "Not listening")
                                .font(.headline)
                                .foregroundStyle(Night.text)
                            if recording {
                                Text("\(detected) breaths heard")
                                    .font(.footnote)
                                    .foregroundStyle(Night.dim)
                            }
                        }
                        Spacer()
                        Text(clock(elapsed)).monospacedDigit().foregroundStyle(Night.dim)
                    }
                    Button {
                        if recording { finish() } else { begin() }
                    } label: {
                        Text(recording ? "Done" : (result == nil ? "Start listening" : "Measure again"))
                            .font(.headline)
                            .foregroundStyle(Night.bg0)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Capsule().fill(LinearGradient(colors: [Night.ember, Night.amber], startPoint: .leading, endPoint: .trailing)))
                    }
                    .buttonStyle(.plain)
                    if let message {
                        Text(message).font(.footnote).foregroundStyle(Night.ember)
                    }
                }

                if let r = result {
                    Card("Result") {
                        Text(String(format: "%.1f breaths per minute", r.bpm))
                            .font(.system(.title2, design: .rounded).weight(.semibold))
                            .foregroundStyle(Night.text)
                        Text("Out \(Int(r.exhaleMs))  ·  hold \(Int(r.holdEmptyMs))  ·  in \(Int(r.inhaleMs))  ·  hold \(Int(r.holdFullMs)) ms")
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(Night.dim)
                        Button {
                            player.baselineBpm = r.bpm
                            dismiss()
                        } label: {
                            Text("Save as my baseline")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Night.amber)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(Night.amber.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                        Button {
                            player.inhaleMs = r.inhaleMs.rounded()
                            player.exhaleMs = r.exhaleMs.rounded()
                            player.holdInMs = r.holdFullMs.rounded()
                            player.holdOutMs = r.holdEmptyMs.rounded()
                            dismiss()
                        } label: {
                            Text("Use as my pace")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Night.amber)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(Night.amber.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(Night.backdrop)
        .fontDesign(.rounded)
        .preferredColorScheme(.dark)
        .onReceive(ticker) { _ in tick() }
        .onDisappear {
            if recording { meter.stop() }
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func begin() {
        message = nil
        result = nil
        if player.isRunning { player.stop() }
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async {
                guard granted else {
                    message = "Microphone access is off. Allow it for MAWJ in Settings."
                    return
                }
                do {
                    try meter.start()
                    peak = 0.01
                    detected = 0
                    elapsed = 0
                    heard = "Waiting for your first exhale"
                    recording = true
                    UIApplication.shared.isIdleTimerDisabled = true   // keep the screen awake while listening
                } catch {
                    message = error.localizedDescription
                }
            }
        }
    }

    private func tick() {
        guard recording else { return }
        let snap = meter.snapshot()
        level = snap.env.last ?? 0
        peak = max(peak * 0.999, level)
        elapsed = Double(snap.env.count) * snap.hop
        let found = BreathMeter.bursts(snap.env, hop: snap.hop)
        detected = (found.segs.count + (found.open ? 0 : 1)) / 2
        if found.segs.isEmpty {
            heard = "Waiting for your first exhale"
        } else if found.open {
            heard = (found.segs.count - 1) % 2 == 0 ? "Out" : "In"
        } else {
            heard = "Pause"
        }
        if elapsed >= limitSec { finish() }
    }

    private func finish() {
        meter.stop()
        recording = false
        let snap = meter.snapshot()
        UIApplication.shared.isIdleTimerDisabled = false
        result = BreathMeter.analyze(snap.env, hop: snap.hop)
        if result == nil {
            message = "I need at least two full breaths and a third exhale. Breathe straight into the microphone and start with an exhale."
        }
    }
}

struct LogView: View {
    @EnvironmentObject var player: Player
    @EnvironmentObject var log: SessionLog

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("PROGRESS")
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .tracking(8)
                    .foregroundStyle(Night.amber)
                    .padding(.top, 6)

                if log.records.isEmpty {
                    Card {
                        Text("Finished sessions show up here.")
                            .foregroundStyle(Night.dim)
                    }
                } else {
                    Card("Breaths per minute") {
                        Chart {
                            ForEach(log.records) { r in
                                LineMark(x: .value("Date", r.date), y: .value("Breaths per min", r.avgBpm))
                                    .foregroundStyle(Night.amber)
                                PointMark(x: .value("Date", r.date), y: .value("Breaths per min", r.avgBpm))
                                    .foregroundStyle(Night.amber)
                            }
                            if player.baselineBpm > 0 {
                                RuleMark(y: .value("Baseline", player.baselineBpm))
                                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                                    .foregroundStyle(Night.dim)
                            }
                        }
                        .frame(height: 180)
                    }
                    ForEach(log.records.reversed()) { r in
                        Card {
                            HStack {
                                Text(r.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Night.text)
                                Spacer()
                                Button { log.delete(r) } label: {
                                    Image(systemName: "trash").font(.footnote).foregroundStyle(Night.dim)
                                }
                                .buttonStyle(.plain)
                            }
                            Text("\(clock(r.durationSec))  ·  \(r.breaths) breaths  ·  \(String(format: "%.2f", r.avgBpm)) per min")
                                .font(.footnote)
                                .monospacedDigit()
                                .foregroundStyle(Night.text)
                            Text("Cycle \(Int(r.startCycleMs)) ms to \(Int(r.endCycleMs)) ms")
                                .font(.footnote)
                                .monospacedDigit()
                                .foregroundStyle(Night.dim)
                            Button("Start next session from this ending pace") {
                                player.adopt(r)
                            }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Night.amber)
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(Night.backdrop)
    }
}
