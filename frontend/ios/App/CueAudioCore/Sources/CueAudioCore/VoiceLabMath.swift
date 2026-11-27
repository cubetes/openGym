import Foundation

/// Voice lab (throwaway test build): the arithmetic and the plain-text table behind the results.
/// One run = every line of one method, timed per line and summed.
public struct VoiceLabRow: Equatable {
    public var name: String
    public var waitSec: Double      // before sound, summed over the lines
    public var makeSec: Double?     // making the audio (nil when the system speaks it live)
    public var audioSec: Double
    public var cpuSec: Double       // app user+system time over the whole run
    public var cpuMakeSec: Double?  // the same, over the making only
    public var wallSec: Double
    public var memBaseMB: Double, memPeakMB: Double, memAfterMB: Double
    public var thermalBefore: String, thermalAfter: String
    public var note: String

    public init(name: String, waitSec: Double = 0, makeSec: Double? = nil, audioSec: Double = 0, cpuSec: Double = 0,
                cpuMakeSec: Double? = nil, wallSec: Double = 0, memBaseMB: Double = 0, memPeakMB: Double = 0,
                memAfterMB: Double = 0, thermalBefore: String = "", thermalAfter: String = "", note: String = "") {
        self.name = name; self.waitSec = waitSec; self.makeSec = makeSec; self.audioSec = audioSec
        self.cpuSec = cpuSec; self.cpuMakeSec = cpuMakeSec; self.wallSec = wallSec
        self.memBaseMB = memBaseMB; self.memPeakMB = memPeakMB; self.memAfterMB = memAfterMB
        self.thermalBefore = thermalBefore; self.thermalAfter = thermalAfter; self.note = note
    }
}

public enum VoiceLabMath {
    /// Make time over audio length; nil when there is no audio to divide by.
    public static func realTimeFactor(make: Double, audio: Double) -> Double? { audio > 0 ? make / audio : nil }

    /// CPU time over wall time, in percent (more than 100 when several cores work); nil for no wall time.
    public static func cpuPercent(cpu: Double, wall: Double) -> Double? { wall > 0 ? cpu / wall * 100 : nil }

    /// The model's reported length when it is in 1...capacity, else the whole window (never cut speech on a bad value).
    public static func usableLength(reported: Int, capacity: Int) -> Int { (1...max(capacity, 1)).contains(reported) ? reported : capacity }

    /// Silence between two joined chunks.
    public static let gapMs = 80
    public static func gapSamples(rate: Int) -> Int { rate * gapMs / 1000 }

    private static func f(_ v: Double?, _ d: Int = 2) -> String { v.map { String(format: "%.\(d)f", $0) } ?? "-" }

    /// The table "Copy results" puts on the clipboard.
    public static func text(rows: [VoiceLabRow], header: [String]) -> String {
        var out = header
        out.append("")
        out.append("run | wait s | make s | audio s | RTF | CPU s | CPU % run | CPU % making | mem MB base/peak/after | thermal | note")
        for r in rows {
            let rtf = r.makeSec.flatMap { realTimeFactor(make: $0, audio: r.audioSec) }
            let mk = r.makeSec.flatMap { m in r.cpuMakeSec.flatMap { cpuPercent(cpu: $0, wall: m) } }
            out.append([r.name, f(r.waitSec), f(r.makeSec), f(r.audioSec), f(rtf), f(r.cpuSec),
                        f(cpuPercent(cpu: r.cpuSec, wall: r.wallSec), 0), f(mk, 0),
                        "\(f(r.memBaseMB, 0))/\(f(r.memPeakMB, 0))/\(f(r.memAfterMB, 0))",
                        r.thermalBefore == r.thermalAfter ? r.thermalAfter : "\(r.thermalBefore)>\(r.thermalAfter)",
                        r.note].joined(separator: " | "))
        }
        return out.joined(separator: "\n")
    }
}
