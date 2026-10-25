import XCTest
@testable import WatchCore

/// The accent the phone sends (frontend lib/accent.js watchAccent), as the watch reads it.
final class AccentTests: XCTestCase {
    func settings(_ json: String) throws -> WatchSettings {
        let snap = try JSONDecoder().decode(Snapshot.self, from: Data(##"{"v":1,"settings":\##(json)}"##.utf8))
        return SessionCore.applySnapshot(SessionState(), snap).settings
    }

    func testTakesSixDigitHexOnly() {
        XCTAssertEqual(HexColor(hex: "#1f3a93"), HexColor(r: 0x1f / 255, g: 0x3a / 255, b: 0x93 / 255))
        XCTAssertEqual(HexColor(hex: "#FFD60A"), HexColor(r: 1, g: 0xd6 / 255, b: 0x0a / 255))
        for bad in [nil, "", "#abc", "1f3a93", "#1f3a9g", "#+1f3a9", "#1f3a93ff", " #1f3a93", "#1f3a93 ", "red", "#ＡＢ"] {
            XCTAssertNil(HexColor(hex: bad), bad ?? "nil")
        }
    }

    func testThePhonesAccentAndInk() throws {
        let s = try settings(##"{"lang":"en","accent":"#5272da","accentInk":"#ffffff"}"##)
        XCTAssertEqual(s.accentColors.accent, HexColor(hex: "#5272da"))
        XCTAssertEqual(s.accentColors.ink, HexColor(hex: "#ffffff"))
    }

    func testAnOlderPhoneSendsNoneAndTheWatchStaysGreen() throws {
        let s = try settings(#"{"lang":"en"}"#)
        XCTAssertNil(s.accent)
        XCTAssertEqual(s.accentColors.accent, HexColor.green)
        XCTAssertEqual(s.accentColors.ink, HexColor.black)
        XCTAssertEqual(WatchSettings().accentColors.accent, HexColor.green)
    }

    func testAMalformedAccentIsTheDefaultWithItsOwnInk() throws {
        // A white ink sent with a colour the watch cannot read would put white on the green.
        let s = try settings(##"{"accent":"url(x)","accentInk":"#ffffff"}"##)
        XCTAssertEqual(s.accentColors.accent, HexColor.green)
        XCTAssertEqual(s.accentColors.ink, HexColor.black)
        // A good accent without a usable ink gets black, which reads on any accent the phone sends.
        let t = try settings(##"{"accent":"#ff375f","accentInk":"white"}"##)
        XCTAssertEqual(t.accentColors.accent, HexColor(hex: "#ff375f"))
        XCTAssertEqual(t.accentColors.ink, HexColor.black)
    }
}
