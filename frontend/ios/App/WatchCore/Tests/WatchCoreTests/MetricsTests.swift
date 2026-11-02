import XCTest
@testable import WatchCore

/// The Metrics page's arithmetic: the clock, the heart-rate freshness, and that its volume and
/// sets are the summary's and progress's own numbers.
final class MetricsTests: XCTestCase {
    func testClock() {
        let cases: [(Double, String)] = [(0, "0:00"), (5.9, "0:05"), (59, "0:59"), (60, "1:00"), (3133, "52:13"),
                                         (3599.9, "59:59"), (3600, "1:00:00"), (3913, "1:05:13"), (36000, "10:00:00")]
        for (t, text) in cases { XCTAssertEqual(Metrics.clock(t), text, "\(t)") }
    }

    func testClockNeverShowsNonsense() {
        for t in [-5, .nan, .infinity] { XCTAssertEqual(Metrics.clock(t), "0:00") }
        XCTAssertFalse(Metrics.clock(1e12).isEmpty)
    }

    func testClockWithoutSeconds() {
        XCTAssertEqual(Metrics.clock(3133, seconds: false), "52:––")
        XCTAssertEqual(Metrics.clock(3913, seconds: false), "1:05:––")
        XCTAssertEqual(Metrics.clock(5, seconds: false), "0:––")
    }

    func testHeartIsShownWhileFresh() {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(Metrics.heart(127.6, at: now.addingTimeInterval(-3), now: now), 128)
        XCTAssertEqual(Metrics.heart(127.6, at: now.addingTimeInterval(-15), now: now), 128)
        XCTAssertNil(Metrics.heart(127.6, at: now.addingTimeInterval(-15.1), now: now))
        XCTAssertEqual(Metrics.heart(127.6, at: now.addingTimeInterval(5), now: now), 128, "ahead of the clock counts as fresh")
    }

    func testHeartIsNilWithoutAReading() {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertNil(Metrics.heart(nil, at: now, now: now))
        XCTAssertNil(Metrics.heart(120, at: nil, now: now))
        XCTAssertNil(Metrics.heart(0, at: now, now: now))
    }

    // MARK: the numbers the page shares with the summary

    func row(_ w: Double, _ r: Double, done: Bool = false, warmup: Bool = false) -> SetRow {
        SetRow(w: w, r: r, sec: nil, done: done, warmup: warmup, at: done ? 1 : nil)
    }

    func ex(_ id: String, _ sets: [SetRow], mode: String = "reps") -> Entry {
        Entry(id: id, name: id, mode: mode, restSec: nil, last: nil, sets: sets)
    }

    func state(_ entries: [Entry], unit: String = "kg") -> SessionState {
        var s = SessionState()
        s.workout = ActiveWorkout(id: "w1", name: "Push", unit: unit, cur: 0, restSec: 90, rest: nil, entries: entries, start: 0)
        return s
    }

    func testSetsDoneAndTotalAgreeWithTheSummary() {
        var side = row(20, 8)
        side.sides = Sides(L: SideRow(w: 20, r: 8, done: false), R: SideRow(w: 20, r: 8, done: false))
        side = SessionCore.markSide(side, "L", w: 20, r: 8, at: 1)
        let s = state([ex("a", [row(40, 10, done: true, warmup: true), row(60, 8, done: true), row(60, 8)]),
                       ex("hold", [SetRow(w: nil, r: nil, sec: 45, done: true, warmup: false, at: 2)], mode: "time"),
                       ex("side", [side]),
                       ex("run", [SetRow(w: nil, r: nil, sec: nil, done: false, warmup: false, at: nil)], mode: "cardio")])
        let p = SessionCore.progress(s)
        XCTAssertEqual(p.done, SessionCore.summary(s.workout!, end: 0).sets)
        XCTAssertEqual(p.done, 2)
        XCTAssertEqual(p.total, 5)
    }

    func testALaterSetDoneOverwritesTheEarlierOne() {
        var s = state([ex("a", [row(60, 8)])])
        s = SessionCore.tick(s, entry: 0, set: 0, w: 60, r: 8, at: 1000, id: "e1").0
        s = SessionCore.tick(s, entry: 0, set: 0, w: 60, r: 6, at: 2000, id: "e2").0
        XCTAssertEqual(SessionCore.summary(s.workout!, end: 0).volume, 360)
        XCTAssertEqual(SessionCore.summary(s.workout!, end: 0).sets, 1)
        XCTAssertEqual(SessionCore.progress(s).done, 1)
    }

    func testAWarmUpIsNotCounted() {
        let s = state([ex("a", [row(40, 10, done: true, warmup: true)])])
        XCTAssertEqual(SessionCore.summary(s.workout!, end: 0).volume, 0)
        XCTAssertEqual(SessionCore.summary(s.workout!, end: 0).sets, 0)
        XCTAssertEqual(SessionCore.progress(s).total, 0)
    }

    func testAnExerciseInItsOwnUnitIsCountedInTheWorkoutsUnit() {
        var e = ex("bench", [row(100, 10, done: true)])
        e.unit = "lb"
        let w = state([e]).workout!
        XCTAssertEqual(SessionCore.summary(w, end: 0).volume, 453.59237, accuracy: 1e-6)
        XCTAssertEqual(SessionCore.summary(w, end: 0).unit, "kg", "the page shows the volume in the workout's unit")
    }
}

/// Pulse recovery, the sparkline and the Effort page's numbers.
final class PulseEffortTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    func testFullRestIsTheDropOverSixtySeconds() {
        let hr: [Metrics.Sample] = [(at(0), 150), (at(30), 130), (at(60), 118), (at(90), 110)]
        XCTAssertEqual(Metrics.recovery(hr, from: at(0), to: at(120)), Metrics.Recovery(drop: 32, partial: false))
    }

    func testShortOrRunningRestUsesTheDropSoFarAndIsPartial() {
        let hr: [Metrics.Sample] = [(at(0), 150), (at(40), 128)]
        XCTAssertEqual(Metrics.recovery(hr, from: at(0), to: at(40)), Metrics.Recovery(drop: 22, partial: true))
    }

    func testMissingReadingsGiveNilAndARisingRateIsNotNegative() {
        XCTAssertNil(Metrics.recovery([], from: at(0), to: at(90)))
        XCTAssertNil(Metrics.recovery([(at(0), 150)], from: at(0), to: at(90)), "nothing near 60 s")
        XCTAssertNil(Metrics.recovery([(at(0), 150), (at(60), 140)], from: at(0), to: at(0)))
        XCTAssertEqual(Metrics.recovery([(at(0), 100), (at(60), 120)], from: at(0), to: at(90))?.drop, 0)
    }

    func testReadingTakesTheNearestWithinTenSeconds() {
        let hr: [Metrics.Sample] = [(at(0), 100), (at(20), 120)]
        XCTAssertEqual(Metrics.reading(hr, near: at(8)), 100)
        XCTAssertEqual(Metrics.reading(hr, near: at(12)), 120)
        XCTAssertNil(Metrics.reading(hr, near: at(31)))
    }

    func testAverageAndRestsFromSetEnds() {
        let hr: [Metrics.Sample] = [(at(0), 150), (at(60), 120), (at(100), 150), (at(130), 135)]
        let rests = Metrics.rests(setEnds: [t0.timeIntervalSince1970 * 1000 + 100_000, t0.timeIntervalSince1970 * 1000], now: at(130))
        XCTAssertEqual(rests.count, 2)
        let avg = Metrics.averageRecovery(hr, rests: rests)
        XCTAssertEqual(avg?.bpm, 23, "(30 + 15) / 2 = 22.5 rounds to 23")
        XCTAssertEqual(avg?.partial, true)
        XCTAssertNil(Metrics.averageRecovery([], rests: rests))
        XCTAssertEqual(Metrics.averageRecovery([(at(0), 100), (at(60), 100.2)], rests: [(at(0), at(90))])?.bpm, 0)
    }

    func testDownsampleKeepsOrderAndCapsTheCount() {
        let hr: [Metrics.Sample] = (0..<100).map { (at(Double($0)), Double(100 + $0)) }
        let d = Metrics.downsample(hr, to: 10)
        XCTAssertEqual(d.count, 10)
        XCTAssertEqual(d[0].1, 104.5, accuracy: 0.001)
        XCTAssertTrue(zip(d, d.dropFirst()).allSatisfy { $0.0 < $1.0 })
        XCTAssertEqual(Metrics.downsample(Array(hr.prefix(5)), to: 10).count, 5)
        XCTAssertTrue(Metrics.downsample(hr, to: 0).isEmpty)
    }

    func testEffortPerExerciseSkipsTheUnrated() {
        let set = SetRow(w: 60, r: 8, sec: nil, done: false, warmup: false, at: nil)
        func entry(_ id: String, _ name: String) -> Entry {
            Entry(id: id, name: name, mode: "reps", restSec: nil, last: nil, sets: [set, set])
        }
        var s = SessionState()
        XCTAssertNil(Metrics.effort(s).average)
        s.workout = ActiveWorkout(id: "w", name: "Push", unit: "kg", cur: 0, restSec: 90, rest: nil,
                                  entries: [entry("a", "Bench"), entry("b", "Row"), entry("c", "Fly")])
        s = SessionCore.tick(s, entry: 0, set: 0, w: 60, r: 8, at: 1, id: "1", effort: Effort.Rating(kind: "rpe", value: 8)).0
        s = SessionCore.tick(s, entry: 0, set: 1, w: 60, r: 8, at: 2, id: "2", effort: Effort.Rating(kind: "rpe", value: 9)).0
        s = SessionCore.tick(s, entry: 1, set: 0, w: 60, r: 8, at: 3, id: "3").0
        s = SessionCore.tick(s, entry: 2, set: 0, w: 60, r: 8, at: 4, id: "4", effort: Effort.Rating(kind: "rpe", value: 7)).0
        let e = Metrics.effort(s)
        XCTAssertEqual(e.rows.map(\.name), ["Bench", "Fly"])
        XCTAssertEqual(e.rows[0].value, 8.5)
        XCTAssertEqual(e.average!, 8, accuracy: 0.001)
        XCTAssertNil(SessionCore.finish(s, at: 5, id: "f").0.efforts, "a finished workout leaves no ratings")
    }
}
