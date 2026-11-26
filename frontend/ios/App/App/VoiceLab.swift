import AVFoundation
import Capacitor
import Foundation
import SwiftUI
import SherpaOnnxC
import UIKit

// Voice lab: a throwaway test build screen that speaks the same lines with each voice method and
// measures what each one costs the phone (wait before sound, make time, CPU, memory, heat).
// Never shipped. The Kokoro model is not in the app: copy it to Documents/kokoro with devicectl
// (model.int8.onnx, voices.bin, tokens.txt, lexicon-us-en.txt, lexicon-zh.txt).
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
    var modelPresent: Bool { FileManager.default.fileExists(atPath: Self.modelDir.appendingPathComponent("model.int8.onnx").path) }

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
        guard !busy else { return }
        busy = true; stopRequested = false
        rows = []
        let b0 = battery(), t0 = thermalName(), start = Date()
        for id in ["speak", "speakBest", "write", "load", "Heart", "Michael", "Emma", "Dora"] {
            for n in 1...(id == "load" ? 1 : 3) where !stopRequested { await run(id, n: id == "load" ? nil : n) }
        }
        batteryNote = "Run all: battery \(b0) -> \(battery()), thermal \(t0) -> \(thermalName()), \(Int(Date().timeIntervalSince(start))) s"
        busy = false; status = stopRequested ? "Stopped" : "Done"
    }

    var resultsText: String {
        VoiceLabMath.text(rows: rows, header: [
            "openGym voice lab", device, "Apple best voice: \(bestName)",
            "Kokoro: kokoro-int8-multi-lang-v1_0 via sherpa-onnx 2.0.3, 2 threads, non-streaming; Spanish uses hand-written IPA",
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
        default: label = "Kokoro \(id)"
        }
        let name = n.map { "\(label) #\($0)" } ?? label
        status = "Running: \(name)"
        if (id == "speakBest" || id == "write") && best == nil {
            rows.append(VoiceLabRow(name: name, note: "skipped: no Enhanced or Premium English voice installed")); return
        }
        if id != "speak" && id != "speakBest" && id != "write" {
            guard modelPresent else { rows.append(VoiceLabRow(name: name, note: "skipped: Model not on this phone")); return }
            if id != "load" && tts == nil { await run("load", n: nil) }
        }
        if id == "load" && tts != nil { rows.append(VoiceLabRow(name: name, note: "already loaded this launch")); return }

        let base = footprintMB(), before = thermalName()
        let sampler = PeakSampler(), cpu0 = cpuSeconds(), wall0 = now()
        sampler.start()
        let t: Totals
        switch id {
        case "speak": t = await speakLines(voice: AVSpeechSynthesisVoice(language: "en-US"))
        case "speakBest": t = await speakLines(voice: best)
        case "write": t = await writeLines(voice: best!)
        case "load": t = await loadKokoro()
        default: t = await kokoroLines(id)
        }
        let wall = now() - wall0, cpu = cpuSeconds() - cpu0, peak = sampler.stop()
        let after = thermalName()
        try? await Task.sleep(nanoseconds: 5_000_000_000)  // retained memory, 5 s later
        rows.append(VoiceLabRow(name: name, waitSec: t.wait, makeSec: t.make, audioSec: t.audio, cpuSec: cpu, cpuMakeSec: t.cpuMake,
                                wallSec: wall, memBaseMB: base, memPeakMB: peak, memAfterMB: footprintMB(),
                                thermalBefore: before, thermalAfter: after, note: t.note))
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

    private func loadKokoro() async -> Totals {
        let dir = Self.modelDir.path
        let c0 = cpuSeconds(), t0 = now()
        let made: SherpaOnnxOfflineTtsWrapper = await Task.detached {
            let kokoro = sherpaOnnxOfflineTtsKokoroModelConfig(
                model: "\(dir)/model.int8.onnx", voices: "\(dir)/voices.bin", tokens: "\(dir)/tokens.txt",
                lexicon: "\(dir)/lexicon-us-en.txt,\(dir)/lexicon-zh.txt")
            var cfg = sherpaOnnxOfflineTtsConfig(model: sherpaOnnxOfflineTtsModelConfig(kokoro: kokoro, numThreads: 2, debug: 0))
            return SherpaOnnxOfflineTtsWrapper(config: &cfg)
        }.value
        tts = made
        kokoroLoaded = true
        return Totals(wait: now() - t0, make: now() - t0, cpuMake: cpuSeconds() - c0, note: "one-off per launch; \(made.sampleRate) Hz, \(made.numSpeakers) speakers")
    }

    private func kokoroLines(_ voice: String) async -> Totals {
        guard let tts = tts, let sid = kokoroSid[voice] else { return Totals(note: "Kokoro not loaded") }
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
                    Button("Run all (3 times each)") { Task { await lab.runAll() } }.disabled(lab.busy)
                    if lab.busy { Button("Stop after this run") { lab.stop() } }
                }
                Section(header: Text("Results")) {
                    ForEach(Array(lab.rows.enumerated()), id: \.offset) { _, r in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.name).font(.subheadline.bold())
                            let rtf = r.makeSec.flatMap { VoiceLabMath.realTimeFactor(make: $0, audio: r.audioSec) }
                            Text(String(format: "wait %.2fs  make %@  audio %.1fs  RTF %@", r.waitSec,
                                        r.makeSec.map { String(format: "%.2fs", $0) } ?? "-", r.audioSec,
                                        rtf.map { String(format: "%.2f", $0) } ?? "-"))
                            Text(String(format: "CPU %.2fs (%.0f%%)  mem %.0f / %.0f / %.0f MB  %@", r.cpuSec,
                                        VoiceLabMath.cpuPercent(cpu: r.cpuSec, wall: r.wallSec) ?? 0, r.memBaseMB, r.memPeakMB, r.memAfterMB, r.thermalAfter))
                            if !r.note.isEmpty { Text(r.note).foregroundColor(.secondary) }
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
