import XCTest
@testable import CueAudioCore

final class VoiceLabMathTests: XCTestCase {
    func testRealTimeFactor() {
        XCTAssertEqual(VoiceLabMath.realTimeFactor(make: 2, audio: 8), 0.25)
        XCTAssertNil(VoiceLabMath.realTimeFactor(make: 2, audio: 0))
    }

    func testUsableLengthTrustsOnlyInRange() {
        XCTAssertEqual(VoiceLabMath.usableLength(reported: 50_000, capacity: 120_000), 50_000)
        XCTAssertEqual(VoiceLabMath.usableLength(reported: 0, capacity: 120_000), 120_000)
        XCTAssertEqual(VoiceLabMath.usableLength(reported: -5, capacity: 120_000), 120_000)
        XCTAssertEqual(VoiceLabMath.usableLength(reported: 130_000, capacity: 120_000), 120_000)
        XCTAssertEqual(VoiceLabMath.gapSamples(rate: 24000), 1920)
    }

    func testCpuPercentCanPass100() {
        XCTAssertEqual(VoiceLabMath.cpuPercent(cpu: 3, wall: 2), 150)
        XCTAssertNil(VoiceLabMath.cpuPercent(cpu: 3, wall: 0))
    }

    func testTextHasHeaderAndOneLinePerRow() {
        let row = VoiceLabRow(name: "Kokoro Heart #1", waitSec: 1, makeSec: 2, audioSec: 8, cpuSec: 3, cpuMakeSec: 2,
                              wallSec: 10, memBaseMB: 100, memPeakMB: 400, memAfterMB: 150,
                              thermalBefore: "nominal", thermalAfter: "fair")
        let lines = VoiceLabMath.text(rows: [row], header: ["iPhone"]).split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0], "iPhone")
        XCTAssertTrue(lines[3].hasPrefix("Kokoro Heart #1 | 1.00 | 2.00 | 8.00 | 0.25 | 3.00 | 30 | 100 | 100/400/150 | nominal>fair"))
    }
}
