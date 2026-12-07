import XCTest
@testable import WhisperMaster

final class PasteKeyCodeTests: XCTestCase {
    func testQwertyKeepsTheAnsiKey() {
        var asked: [(CGKeyCode, Bool)] = []
        let code = PasteKeyCode.resolve { key, command in
            asked.append((key, command))
            return key == 0x09 ? "v" : "x"
        }
        XCTAssertEqual(code, 0x09)
        XCTAssertEqual(asked.count, 1, "the ANSI key is tried first and settles it")
    }

    func testDvorakFindsVOnItsOwnKey() {
        // Dvorak puts V on the key QWERTY calls period (0x2F).
        XCTAssertEqual(PasteKeyCode.resolve { key, _ in key == 0x2F ? "v" : "k" }, 0x2F)
    }

    func testEveryTranslationIsAskedWithCommandDown() {
        var states = Set<Bool>()
        _ = PasteKeyCode.resolve { _, command in states.insert(command); return nil }
        XCTAssertEqual(states, [true])
    }

    func testTheLowestKeyWinsWhenSeveralTypeV() {
        XCTAssertEqual(PasteKeyCode.resolve { key, _ in key == 5 || key == 40 ? "v" : nil }, 5)
        XCTAssertEqual(PasteKeyCode.resolve { key, _ in key == 0x09 || key == 0 ? "v" : nil }, 0x09)
    }

    func testNoVAnywhereFallsBackToTheAnsiKey() {
        var asked = Set<CGKeyCode>()
        let code = PasteKeyCode.resolve { key, _ in asked.insert(key); return "й" }
        XCTAssertEqual(code, 0x09)
        XCTAssertEqual(asked, Set((0...127).map { CGKeyCode($0) }), "keys 0 to 127 are all tried")
    }

    @MainActor
    func testTheCurrentLayoutResolvesToAKeyCode() {
        XCTAssertLessThan(PasteKeyCode.current(), 128)
    }
}
