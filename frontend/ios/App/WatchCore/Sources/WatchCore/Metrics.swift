import Foundation

/// The Metrics page's own arithmetic. Volume and sets are SessionCore's (summary, progress), not repeated here.
enum Metrics {
    /// A heart-rate reading older than this is not "now" any more.
    static let staleAfter: TimeInterval = 15

    /// "7:05", "52:13", "1:05:13". `seconds: false` (the system only redraws once a minute): "52:––".
    static func clock(_ elapsed: Double, seconds: Bool = true) -> String {
        let t = elapsed.isFinite ? Int(min(max(elapsed, 0), 1e7)) : 0
        let h = t / 3600, m = t % 3600 / 60, s = t % 60
        let tail = seconds ? String(format: "%02d", s) : "––"
        return h > 0 ? String(format: "%d:%02d:", h, m) + tail : "\(m):" + tail
    }

    /// Whole bpm to show, or nil: no reading, a zero one, or one older than 15 s (paused session, loose strap).
    /// A reading stamped ahead of the clock counts as fresh.
    static func heart(_ bpm: Double?, at: Date?, now: Date) -> Int? {
        guard let bpm, bpm > 0, let at, now.timeIntervalSince(at) <= staleAfter else { return nil }
        return Int(bpm.rounded())
    }
}

/// Pulse and Effort pages: recovery between sets, the sparkline, effort per exercise.
extension Metrics {
    /// A reading further than this from the wanted moment is not that moment's.
    static let nearWithin: TimeInterval = 10
    static let recoverySpan: TimeInterval = 60

    typealias Sample = (Date, Double)

    /// How far the heart rate fell over one rest. `partial`: the rest was shorter than a minute (or is still running).
    struct Recovery: Equatable {
        var drop: Double
        var partial: Bool
    }

    /// The reading nearest `t` within `nearWithin`, or nil. `samples` are sorted by time.
    static func reading(_ samples: [Sample], near t: Date) -> Double? {
        var lo = 0, hi = samples.count
        while lo < hi { let mid = (lo + hi) / 2; if samples[mid].0 < t { lo = mid + 1 } else { hi = mid } }
        let best = [lo - 1, lo].filter { samples.indices.contains($0) }
            .min { abs(samples[$0].0.timeIntervalSince(t)) < abs(samples[$1].0.timeIntervalSince(t)) }
        guard let i = best, abs(samples[i].0.timeIntervalSince(t)) <= nearWithin, samples[i].1 > 0 else { return nil }
        return samples[i].1
    }

    /// The rests between the done sets: each from one set's end to the next set's end (the watch
    /// only knows when a set was ticked), the last one up to `now`. `ends` in ms since 1970, as `SetRow.at`.
    static func rests(setEnds ends: [Double], now: Date) -> [(from: Date, to: Date)] {
        let t = ends.sorted().map { Date(timeIntervalSince1970: $0 / 1000) }
        return zip(t, t.dropFirst() + [now]).map { (from: $0, to: $1) }
    }

    /// One rest's recovery: the reading at its start minus the one 60 s later, or minus the one at
    /// its end when it is shorter (partial). Nil without both readings or with no time passed.
    static func recovery(_ samples: [Sample], from: Date, to: Date) -> Recovery? {
        let len = to.timeIntervalSince(from)
        guard len > 0, let a = reading(samples, near: from) else { return nil }
        let partial = len < recoverySpan
        guard let b = reading(samples, near: partial ? to : from.addingTimeInterval(recoverySpan)) else { return nil }
        return Recovery(drop: max(0, a - b), partial: partial)
    }

    /// The mean drop in whole bpm over the rests that have one; nil when none do. Never "-0".
    static func averageRecovery(_ samples: [Sample], rests: [(from: Date, to: Date)]) -> (bpm: Int, partial: Bool)? {
        let all = rests.compactMap { recovery(samples, from: $0.from, to: $0.to) }
        guard !all.isEmpty else { return nil }
        let mean = all.map(\.drop).reduce(0, +) / Double(all.count)
        return (Int(mean.rounded()), all.contains { $0.partial })
    }

    /// At most `n` points for drawing: buckets of consecutive samples, each averaged in time and value.
    static func downsample(_ samples: [Sample], to n: Int) -> [Sample] {
        guard n > 0 else { return [] }
        guard samples.count > n else { return samples }
        return (0..<n).map { i in
            let chunk = samples[(i * samples.count / n)..<((i + 1) * samples.count / n)]
            let t = chunk.map { $0.0.timeIntervalSince1970 }.reduce(0, +) / Double(chunk.count)
            return (Date(timeIntervalSince1970: t), chunk.map(\.1).reduce(0, +) / Double(chunk.count))
        }
    }

    /// One exercise's mean effort today.
    struct ExerciseEffort: Equatable {
        var id: String
        var name: String
        var value: Double
    }

    /// Today's effort: one row per exercise with a rating (the mean of its rated sets) and the
    /// mean over every rated set. Exercises without a rating are left out; nothing rated: no rows, nil.
    static func effort(_ s: SessionState) -> (rows: [ExerciseEffort], average: Double?) {
        guard let w = s.workout, let efforts = s.efforts else { return ([], nil) }
        var rows: [ExerciseEffort] = [], all: [Double] = []
        for e in w.entries {
            let v = e.sets.indices.compactMap { efforts[SessionCore.key(e.id, $0)] }
            guard !v.isEmpty else { continue }
            all += v
            rows.append(ExerciseEffort(id: e.id, name: e.name, value: v.reduce(0, +) / Double(v.count)))
        }
        return (rows, all.isEmpty ? nil : all.reduce(0, +) / Double(all.count))
    }
}
