import AVFoundation
import Capacitor
import CoreML
import Foundation
import SwiftUI
import SherpaOnnxC
import UIKit

// Voice lab: a throwaway test build screen that speaks the same lines with each voice method and
// measures what each one costs the phone (wait before sound, make time, CPU, memory, heat).
// Never shipped. The Kokoro model is not in the app: copy it to Documents/kokoro with devicectl
// (model.int8.onnx, voices.bin, tokens.txt, lexicon-us-en.txt, lexicon-zh.txt).
// Round 2 adds two Neural Engine methods: the same sherpa model with provider "coreml", and soniqo's
// speech-swift KokoroTTS (Core ML, Documents/kokoro-coreml, vendored in VoiceLab/vendor/KokoroCoreML).
//
// Round 3 adds the INT8 Core ML model (aufklarer/Kokoro-82M-CoreML-INT8, Documents/kokoro-coreml-int8) as its own
// engine, "ane8", with extra voices; chunks are trimmed to their speech and joined with an 80 ms gap.
//
// Not counted here: Apple's voices run partly in a system process, and Neural Engine or GPU time
// is not CPU time, so those costs are only partly visible in getrusage and phys_footprint.

@objc(VoiceLabPlugin)
public class VoiceLabPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "VoiceLabPlugin"
    public let jsName = "VoiceLab"
    public let pluginMethods: [CAPPluginMethod] = [CAPPluginMethod(name: "open", returnType: CAPPluginReturnPromise)]

    @objc func open(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            let host = UIHostingController(rootView: VoiceLabView())
            host.modalPresentationStyle = .fullScreen
            self.bridge?.viewController?.present(host, animated: true)
            call.resolve()
        }
    }
}

// MARK: - what is spoken

private let enLines = [
    "1 rep more than last time. Breathe. You earned this break.",
    "Last time, 80 kilos for 8 reps.",
    "Rest is over.",
    "Nice job getting in a Thursday evening session. That's your third workout this week, and your bench has gone up 5 kilos over the last 4 weeks. Let's get moving.",
]
// sherpa 2.0.3 no longer phonemizes Spanish itself, so these are hand-written IPA (espeak-style) for the two lines.
private let esLines: [(text: String, ipa: [String])] = [
    ("Esa serie fue dura. Tómate el descanso completo.", ["ˈesa sˈeɾje fˈwe dˈuɾa.", "tˈomate el deskˈanso komplˈeto."]),
    ("Se acabó el descanso.", ["se akaβˈo el deskˈanso."]),
]
private let kokoroSid = ["Heart": 3, "Michael": 16, "Emma": 21, "Dora": 28]  // kokoro-int8-multi-lang-v1_0 voice order

// MARK: - measuring

private func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

private func cpuSeconds() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
    return s(u.ru_utime) + s(u.ru_stime)
}

private func thermalName() -> String {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "?"
    }
}

/// Peak memory, sampled every 10 ms on a background queue, only between start() and stop().
private final class PeakSampler {
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var peak = 0.0

    func start() {
        peak = footprintMB()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now(), repeating: .milliseconds(10))
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let m = footprintMB()
            self.lock.lock(); if m > self.peak { self.peak = m }; self.lock.unlock()
        }
        timer = t
        t.resume()
    }

    func stop() -> Double {
        timer?.cancel(); timer = nil
        lock.lock(); defer { lock.unlock() }
        return max(peak, footprintMB())
    }
}

private func now() -> Double { CFAbsoluteTimeGetCurrent() }

/// What a method's body reports back; the runner adds CPU, memory and heat around it.
private struct Totals {
    var wait = 0.0, audio = 0.0
    var make: Double?
    var cpuMake: Double?
    var note = ""
    var clip: [Float]?  // the audio of an ANE row, for its play button
}

private final class SpeakWatcher: NSObject, AVSpeechSynthesizerDelegate {
    var started: (() -> Void)?
    var finished: (() -> Void)?
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart u: AVSpeechUtterance) { started?() }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { finished?() }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { finished?() }
}

private final class FirstChunk { var at = 0.0 }

// MARK: - the runner

@MainActor
final class VoiceLabRunner: ObservableObject {
    @Published var rows: [VoiceLabRow] = []
    @Published var status = "Idle"
    @Published var busy = false
    @Published var kokoroLoaded = false
    @Published var batteryNote = ""

    private var stopRequested = false
    private var tts: SherpaOnnxOfflineTtsWrapper?
    private var ane: KokoroTTSModel?
    private var ane8: KokoroTTSModel?
    private var loadedKind: String?  // "cpu", "coreml", "ane" or "ane8": only one Kokoro engine is held at a time
    private var clips: [Int: [Float]] = [:]  // last audio of an ANE row, by row index, for its play button
    @Published var playing = false
    private let synth = AVSpeechSynthesizer()
    private let watcher = SpeakWatcher()
    // Its own synthesizer, no delegate: a write on `synth` reached the speak watcher and resumed a spent continuation.
    private let writer = AVSpeechSynthesizer()

    /// The best installed English voice, only if it is Enhanced or Premium.
    let best: AVSpeechSynthesisVoice? = {
        let en = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") && $0.quality.rawValue >= AVSpeechSynthesisVoiceQuality.enhanced.rawValue }
        return en.max { ($0.quality.rawValue, $0.language == "en-US" ? 1 : 0) < ($1.quality.rawValue, $1.language == "en-US" ? 1 : 0) }
    }()
    var bestName: String { best.map { "\($0.name) (\($0.quality.rawValue >= 3 ? "Premium" : "Enhanced"), \($0.language))" } ?? "none installed" }

    static var modelDir: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("kokoro") }
    static var aneDir: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("kokoro-coreml") }
    static var ane8Dir: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("kokoro-coreml-int8") }
    var ane8Present: Bool { FileManager.default.fileExists(atPath: Self.ane8Dir.appendingPathComponent("kokoro_5s.mlmodelc").path) }
    var modelPresent: Bool { FileManager.default.fileExists(atPath: Self.modelDir.appendingPathComponent("model.int8.onnx").path) }
    var anePresent: Bool { FileManager.default.fileExists(atPath: Self.aneDir.appendingPathComponent("kokoro_5s.mlmodelc").path) }

    /// Which engine a Kokoro row id belongs to.
    private func kind(_ id: String) -> String? {
        switch id {
        case "load", "Heart", "Michael", "Emma", "Dora": return "cpu"
        case "loadCoreML", "HeartCoreML": return "coreml"
        case "loadANE", "HeartANE": return "ane"
        case "loadANE8", "HeartANE8", "MichaelANE8", "EmmaANE8", "DoraANE8": return "ane8"
        default: return nil
        }
    }

    init() {
        synth.delegate = watcher
        UIDevice.current.isBatteryMonitoringEnabled = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    var device: String {
        var sys = utsname(); uname(&sys)
        let id = withUnsafePointer(to: &sys.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
        return "\(id), iOS \(UIDevice.current.systemVersion)"
    }

    func stop() { stopRequested = true }
    private func battery() -> String { UIDevice.current.batteryLevel < 0 ? "?" : String(format: "%.0f%%", UIDevice.current.batteryLevel * 100) }

    // MARK: entry points

    func runOne(_ id: String) async {
        guard !busy else { return }
        busy = true; stopRequested = false
        await run(id, n: nil)
        busy = false; status = "Done"
    }

    func runAll() async {
        await batteryRun(["speak", "speakBest", "write", "load", "Heart", "Michael", "Emma", "Dora"], name: "Run all")
    }

    func runNeuralEngine() async {
        await batteryRun(["loadANE", "HeartANE", "loadANE8", "HeartANE8", "MichaelANE8", "EmmaANE8", "DoraANE8"], name: "Neural Engine tests")
    }

    func hasClip(_ row: Int) -> Bool { clips[row] != nil }

    func playClip(_ row: Int) async {
        guard !playing, !busy, let c = clips[row] else { return }
        playing = true
        await play(c, rate: KokoroTTSModel.outputSampleRate)
        playing = false
    }

    /// Each id once (a load) or three times, one after another, with the battery and heat line at the end.
    private func batteryRun(_ ids: [String], name: String) async {
        guard !busy else { return }
        busy = true; stopRequested = false
        rows = []; clips = [:]
        let b0 = battery(), t0 = thermalName(), start = Date()
        for id in ids {
            let once = id.hasPrefix("load") || Self.extraVoice[id] != nil
            for n in 1...(once ? 1 : 3) where !stopRequested { await run(id, n: once ? nil : n) }
        }
        batteryNote = "\(name): battery \(b0) -> \(battery()), thermal \(t0) -> \(thermalName()), \(Int(Date().timeIntervalSince(start))) s"
        busy = false; status = stopRequested ? "Stopped" : "Done"
    }

    /// INT8 extra voices: row id -> (voice preset, language). One run each, so the owner can listen.
    private static let extraVoice: [String: (voice: String, lang: String)] = [
        "MichaelANE8": ("am_michael", "en"), "EmmaANE8": ("bf_emma", "en"), "DoraANE8": ("ef_dora", "es")]

    var resultsText: String {
        VoiceLabMath.text(rows: rows, header: [
            "openGym voice lab", device, "Apple best voice: \(bestName)",
            "Kokoro: kokoro-int8-multi-lang-v1_0 via sherpa-onnx 2.0.3, 2 threads, non-streaming; Spanish uses hand-written IPA",
            "Engines: Kokoro = sherpa-onnx, onnxruntime CPU provider, 2 threads | Kokoro CoreML = same sherpa model, provider coreml, 2 threads | Kokoro ANE = speech-swift KokoroTTS (Core ML fp16, kokoro_5s, MLComputeUnits.cpuAndNeuralEngine) | Kokoro ANE INT8 = the same code on aufklarer/Kokoro-82M-CoreML-INT8; ANE loads include one warm-up synthesis; ANE chunks are trimmed to their speech and joined with an 80 ms gap",
            batteryNote,
        ].filter { !$0.isEmpty })
    }

    // MARK: one run

    private func run(_ id: String, n: Int?) async {
        let label: String
        switch id {
        case "speak": label = "Apple default, speak"
        case "speakBest": label = "Apple best, speak"
        case "write": label = "Apple best, write+play"
        case "load": label = "Kokoro load (cold)"
        case "loadCoreML": label = "Kokoro CoreML load"
        case "loadANE": label = "Kokoro ANE load"
        case "HeartCoreML": label = "Kokoro CoreML Heart"
        case "HeartANE": label = "Kokoro ANE Heart"
        case "loadANE8": label = "Kokoro ANE INT8 load"
        case "HeartANE8": label = "Kokoro ANE INT8 Heart"
        case "MichaelANE8": label = "Kokoro ANE INT8 Michael"
        case "EmmaANE8": label = "Kokoro ANE INT8 Emma"
        case "DoraANE8": label = "Kokoro ANE INT8 Dora (Spanish)"
        default: label = "Kokoro \(id)"
        }
        let name = n.map { "\(label) #\($0)" } ?? label
        status = "Running: \(name)"
        if (id == "speakBest" || id == "write") && best == nil {
            rows.append(VoiceLabRow(name: name, note: "skipped: no Enhanced or Premium English voice installed")); return
        }
        if id == "loadCoreML" || id == "HeartCoreML" {
            // onnxruntime's Core ML provider throws a C++ exception on the int8 Kokoro model (crash 2026-11-27); Swift cannot catch it.
            rows.append(VoiceLabRow(name: name, note: "skipped: onnxruntime Core ML provider throws on the int8 Kokoro model (crash 2026-11-27)")); return
        }
        var released = ""
        if let k = kind(id) {
            guard k == "ane" ? anePresent : k == "ane8" ? ane8Present : modelPresent else { rows.append(VoiceLabRow(name: name, note: "skipped: Model not on this phone")); return }
            if !id.hasPrefix("load") && loadedKind != k { await run(k == "cpu" ? "load" : k == "coreml" ? "loadCoreML" : k == "ane" ? "loadANE" : "loadANE8", n: nil) }
            if id.hasPrefix("load") {
                if loadedKind == k { rows.append(VoiceLabRow(name: name, note: "already loaded this launch")); return }
                released = await release()
            }
        }

        let base = footprintMB(), before = thermalName()
        let sampler = PeakSampler(), cpu0 = cpuSeconds(), wall0 = now()
        sampler.start()
        var t: Totals
        switch id {
        case "speak": t = await speakLines(voice: AVSpeechSynthesisVoice(language: "en-US"))
        case "speakBest": t = await speakLines(voice: best)
        case "write": t = await writeLines(voice: best!)
        case "load": t = await loadKokoro(coreML: false)
        case "loadCoreML": t = await loadKokoro(coreML: true)
        case "loadANE": t = await loadANE(int8: false)
        case "HeartANE": t = await aneLines(int8: false, voice: "af_heart", lang: "en")
        case "loadANE8": t = await loadANE(int8: true)
        case "HeartANE8": t = await aneLines(int8: true, voice: "af_heart", lang: "en")
        case "MichaelANE8", "EmmaANE8", "DoraANE8":
            let v = Self.extraVoice[id]!
            if FileManager.default.fileExists(atPath: Self.ane8Dir.appendingPathComponent("voices/\(v.voice).json").path) {
                t = await aneLines(int8: true, voice: v.voice, lang: v.lang)
            } else { t = Totals(note: "skipped: voice \(v.voice) not in the INT8 folder") }
        default: t = await kokoroLines(id)
        }
        t.note = released + t.note
        let wall = now() - wall0, cpu = cpuSeconds() - cpu0, peak = sampler.stop()
        let after = thermalName()
        try? await Task.sleep(nanoseconds: 5_000_000_000)  // retained memory, 5 s later
        rows.append(VoiceLabRow(name: name, waitSec: t.wait, makeSec: t.make, audioSec: t.audio, cpuSec: cpu, cpuMakeSec: t.cpuMake,
                                wallSec: wall, memBaseMB: base, memPeakMB: peak, memAfterMB: footprintMB(),
                                thermalBefore: before, thermalAfter: after, note: t.note))
        if let c = t.clip { clips[rows.count - 1] = c }
    }

    // MARK: Apple, speak

    private func speakLines(voice: AVSpeechSynthesisVoice?) async -> Totals {
        var t = Totals()
        for line in enLines {
            let u = AVSpeechUtterance(string: line)
            u.voice = voice
            let t0 = now()
            var startedAt = 0.0
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                watcher.started = { startedAt = now() }
                // Clears itself: didFinish and didCancel may both fire, and a continuation resumes once.
                watcher.finished = { [weak watcher] in watcher?.started = nil; watcher?.finished = nil; c.resume() }
                synth.speak(u)
            }
            let end = now()
            if startedAt == 0 { startedAt = end; t.note = "no didStart" }
            t.wait += startedAt - t0
            t.audio += end - startedAt  // time spent speaking: the length heard
        }
        return t
    }

    // MARK: Apple, write to file, then play

    private func writeLines(voice: AVSpeechSynthesisVoice) async -> Totals {
        var t = Totals(make: 0, cpuMake: 0)
        for (i, line) in enLines.enumerated() {
            let u = AVSpeechUtterance(string: line)
            u.voice = voice
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("voicelab-\(i).caf")
            try? FileManager.default.removeItem(at: url)
            let lock = NSLock()
            var first = 0.0, done = 0.0, frames = 0.0
            var file: AVAudioFile?
            var rate = 22050.0
            let t0 = now(), c0 = cpuSeconds()
            writer.write(u) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                lock.lock(); defer { lock.unlock() }
                if pcm.frameLength == 0 { if done == 0 { done = now() }; return }
                if first == 0 { first = now() }
                if file == nil { rate = pcm.format.sampleRate; file = try? AVAudioFile(forWriting: url, settings: pcm.format.settings) }
                try? file?.write(from: pcm)
                frames += Double(pcm.frameLength)
            }
            var waited = 0.0
            while true {  // the callback ends with an empty buffer; give up after 30 s
                lock.lock(); let d = done; lock.unlock()
                if d != 0 || waited > 30 { break }
                try? await Task.sleep(nanoseconds: 20_000_000); waited += 0.02
            }
            lock.lock()
            let cpuMake = cpuSeconds() - c0
            let make = (done == 0 ? now() : done) - t0, wait = (first == 0 ? make : first - t0), secs = frames / rate
            let noAudio = first == 0
            file = nil
            lock.unlock()
            t.wait += wait; t.make = (t.make ?? 0) + make; t.cpuMake = (t.cpuMake ?? 0) + cpuMake; t.audio += secs
            if noAudio { t.note = "write gave no audio"; continue }
            if let p = try? AVAudioPlayer(contentsOf: url) {
                p.play()
                while p.isPlaying { try? await Task.sleep(nanoseconds: 50_000_000) }
            }
        }
        if t.note.isEmpty { t.note = "wait = first buffer; sound starts after make" }
        return t
    }

    // MARK: Kokoro

    /// Drops any loaded Kokoro engine and waits ~1 s so the next memory rows are not stacked on it.
    private func release() async -> String {
        guard let was = loadedKind else { return "" }
        tts = nil; ane = nil; ane8 = nil; loadedKind = nil; kokoroLoaded = false
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        return "released the \(was) engine first; "
    }

    private func loadKokoro(coreML: Bool) async -> Totals {
        let dir = Self.modelDir.path
        let c0 = cpuSeconds(), t0 = now()
        let made: SherpaOnnxOfflineTtsWrapper = await Task.detached {
            let kokoro = sherpaOnnxOfflineTtsKokoroModelConfig(
                model: "\(dir)/model.int8.onnx", voices: "\(dir)/voices.bin", tokens: "\(dir)/tokens.txt",
                lexicon: "\(dir)/lexicon-us-en.txt,\(dir)/lexicon-zh.txt")
            var cfg = sherpaOnnxOfflineTtsConfig(model: sherpaOnnxOfflineTtsModelConfig(kokoro: kokoro, numThreads: 2, debug: 0, provider: coreML ? "coreml" : "cpu"))
            let w = SherpaOnnxOfflineTtsWrapper(config: &cfg)
            if coreML { _ = w.generate(text: "Hello.", sid: 3, speed: 1.0) }  // Core ML compiles on first use; count it in the load
            return w
        }.value
        tts = made
        loadedKind = coreML ? "coreml" : "cpu"
        kokoroLoaded = true
        return Totals(wait: now() - t0, make: now() - t0, cpuMake: cpuSeconds() - c0,
                      note: "one-off per launch; \(made.sampleRate) Hz, \(made.numSpeakers) speakers" + (coreML ? "; includes one warm-up line" : ""))
    }

    private func loadANE(int8: Bool) async -> Totals {
        let dir = int8 ? Self.ane8Dir : Self.aneDir
        let c0 = cpuSeconds(), t0 = now()
        do {
            let m = try await Task.detached { try await KokoroTTSModel.fromPretrained(cacheDir: dir, computeUnits: .cpuAndNeuralEngine, warmUp: true) }.value
            if int8 { ane8 = m } else { ane = m }
        } catch {
            return Totals(wait: now() - t0, make: now() - t0, cpuMake: cpuSeconds() - c0, note: "load failed: \(error)")
        }
        loadedKind = int8 ? "ane8" : "ane"
        kokoroLoaded = true
        return Totals(wait: now() - t0, make: now() - t0, cpuMake: cpuSeconds() - c0, note: "one-off per launch; Core ML \(int8 ? "INT8" : "fp16"), cpuAndNeuralEngine; includes one warm-up line")
    }

    private func aneLines(int8: Bool, voice: String, lang: String) async -> Totals {
        guard let model = int8 ? ane8 : ane else { return Totals(note: "Kokoro ANE not loaded") }
        var t = Totals(make: 0, cpuMake: 0)
        var clip: [Float] = []
        let lines = lang == "es" ? esLines.map(\.text) : enLines
        for line in lines {
            let c0 = cpuSeconds(), t0 = now()
            let (samples, firstAt, err): ([Float], Double, String) = await Task.detached {
                var all: [Float] = [], first = 0.0
                do {
                    try model.synthesizeChunks(text: line, voice: voice, language: lang, speed: 1.0) { chunk, _ in
                        if first == 0 && !chunk.isEmpty { first = CFAbsoluteTimeGetCurrent() }
                        all.append(contentsOf: chunk)
                    }
                } catch { return ([], 0, "\(error)") }
                return (all, first, "")
            }.value
            let make = now() - t0
            t.make = (t.make ?? 0) + make
            t.cpuMake = (t.cpuMake ?? 0) + (cpuSeconds() - c0)
            t.wait += firstAt == 0 ? make : firstAt - t0
            if samples.isEmpty { t.note = err.isEmpty ? "no audio made" : "failed: \(err)"; continue }
            t.audio += Double(samples.count) / Double(KokoroTTSModel.outputSampleRate)
            clip += samples + [Float](repeating: 0, count: KokoroTTSModel.outputSampleRate / 3)  // a pause between lines
            await play(samples, rate: KokoroTTSModel.outputSampleRate)
        }
        t.clip = clip.isEmpty ? nil : clip
        if t.note.isEmpty { t.note = "\(voice); audio = trimmed length; wait = first chunk; played after all made" }
        return t
    }

    private func kokoroLines(_ voice: String) async -> Totals {
        guard loadedKind != "ane", loadedKind != "ane8", let tts = tts, let sid = kokoroSid[voice == "HeartCoreML" ? "Heart" : voice] else { return Totals(note: "Kokoro not loaded") }
        var t = Totals(make: 0, cpuMake: 0)
        let spanish = voice == "Dora"
        for i in 0..<(spanish ? esLines.count : enLines.count) {
            let text = spanish ? esLines[i].text : enLines[i]
            let phon: [[Int32]] = spanish ? esLines[i].ipa.map { $0.unicodeScalars.map { Int32($0.value) } } : []
            let c0 = cpuSeconds(), t0 = now()
            let (samples, rate, firstAt): ([Float], Int, Double) = await Task.detached {
                let probe = FirstChunk()
                let cb: TtsProgressCallbackWithArg = { _, _, _, arg in
                    let p = Unmanaged<FirstChunk>.fromOpaque(arg!).takeUnretainedValue()
                    if p.at == 0 { p.at = CFAbsoluteTimeGetCurrent() }
                    return 1
                }
                let gen = SherpaOnnxGenerationConfigSwift(silenceScale: 0.2, speed: 1.0, sid: sid, phonemeCodepoints: phon)
                let audio = tts.generateWithConfig(text: text, config: gen, callback: cb, arg: Unmanaged.passUnretained(probe).toOpaque())
                return (audio.samples, Int(audio.sampleRate), probe.at)
            }.value
            let make = now() - t0
            t.make = (t.make ?? 0) + make
            t.cpuMake = (t.cpuMake ?? 0) + (cpuSeconds() - c0)
            t.wait += firstAt == 0 ? make : firstAt - t0  // first chunk from sherpa's callback
            if samples.isEmpty { t.note = "no audio made"; continue }
            t.audio += Double(samples.count) / Double(rate)
            await play(samples, rate: rate)
        }
        if t.note.isEmpty { t.note = "wait = first chunk; played after all made" }
        return t
    }

    private func play(_ samples: [Float], rate: Int) async {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buf.frameLength = buf.frameCapacity
        samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        do { try engine.start() } catch { return }
        node.play()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            node.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { _ in c.resume() }
        }
        node.stop(); engine.stop()
    }
}

// MARK: - the screen

struct VoiceLabView: View {
    @StateObject private var lab = VoiceLabRunner()
    @Environment(\.presentationMode) private var presentation

    private func row(_ title: String, _ id: String) -> some View {
        Button(title) { Task { await lab.runOne(id) } }.disabled(lab.busy)
    }

    var body: some View {
        NavigationView {
            List {
                Section(footer: Text("Apple's voices run partly in a system process, so their CPU and memory are only partly counted here.")) {
                    Text("Apple best voice: \(lab.bestName)")
                    Text(lab.modelPresent ? "Kokoro model: on this phone" + (lab.kokoroLoaded ? ", loaded" : "") : "Model not on this phone")
                    Text(lab.anePresent ? "Kokoro Core ML model: on this phone" : "Core ML model not on this phone")
                    Text(lab.ane8Present ? "Kokoro Core ML INT8 model: on this phone" : "Core ML INT8 model not on this phone")
                    Text(lab.status).foregroundColor(.secondary)
                }
                Section(header: Text("Methods")) {
                    row("Apple, default voice, speak", "speak")
                    row("Apple, best voice, speak", "speakBest")
                    row("Apple, best voice, write to file", "write")
                    row("Kokoro load (cold, once)", "load")
                    row("Kokoro Heart", "Heart")
                    row("Kokoro Michael", "Michael")
                    row("Kokoro Emma", "Emma")
                    row("Kokoro Dora (Spanish)", "Dora")
                    row("Kokoro CoreML load (sherpa, cold)", "loadCoreML")
                    row("Kokoro CoreML Heart (sherpa)", "HeartCoreML")
                    row("Kokoro ANE load (speech-swift, cold)", "loadANE")
                    row("Kokoro ANE Heart (speech-swift)", "HeartANE")
                    row("Kokoro ANE INT8 load (cold)", "loadANE8")
                    row("Kokoro ANE INT8 Heart", "HeartANE8")
                    row("Kokoro ANE INT8 Michael", "MichaelANE8")
                    row("Kokoro ANE INT8 Emma", "EmmaANE8")
                    row("Kokoro ANE INT8 Dora (Spanish)", "DoraANE8")
                    Button("Run all (3 times each)") { Task { await lab.runAll() } }.disabled(lab.busy)
                    Button("Run Neural Engine tests only") { Task { await lab.runNeuralEngine() } }.disabled(lab.busy)
                    if lab.busy { Button("Stop after this run") { lab.stop() } }
                }
                Section(header: Text("Results")) {
                    ForEach(Array(lab.rows.enumerated()), id: \.offset) { i, r in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.name).font(.subheadline.bold())
                            let rtf = r.makeSec.flatMap { VoiceLabMath.realTimeFactor(make: $0, audio: r.audioSec) }
                            Text(String(format: "wait %.2fs  make %@  audio %.1fs  RTF %@", r.waitSec,
                                        r.makeSec.map { String(format: "%.2fs", $0) } ?? "-", r.audioSec,
                                        rtf.map { String(format: "%.2f", $0) } ?? "-"))
                            Text(String(format: "CPU %.2fs (%.0f%%)  mem %.0f / %.0f / %.0f MB  %@", r.cpuSec,
                                        VoiceLabMath.cpuPercent(cpu: r.cpuSec, wall: r.wallSec) ?? 0, r.memBaseMB, r.memPeakMB, r.memAfterMB, r.thermalAfter))
                            if !r.note.isEmpty { Text(r.note).foregroundColor(.secondary) }
                            if lab.hasClip(i) { Button("Play last audio") { Task { await lab.playClip(i) } }.disabled(lab.busy || lab.playing) }
                        }.font(.caption.monospacedDigit())
                    }
                    if !lab.batteryNote.isEmpty { Text(lab.batteryNote).font(.caption) }
                    Button("Copy results") { UIPasteboard.general.string = lab.resultsText }.disabled(lab.rows.isEmpty)
                }
            }
            .navigationTitle("Voice lab (test build)")
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Close") { presentation.wrappedValue.dismiss() } } }
        }
        .navigationViewStyle(.stack)
    }
}
