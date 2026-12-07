import AppKit
import XCTest
@testable import WhisperMaster

/// `PasteboardSnapshot` on private pasteboards (`withUniqueName`), so a run never touches the
/// developer's clipboard. It reads on the main actor on purpose: see the type's doc comment for
/// the measurement that shows `NSPasteboard` is not safe to read from two threads.
@MainActor
final class PasteboardSnapshotTests: XCTestCase {
    private var boards: [NSPasteboard] = []

    override func tearDown() {
        boards.forEach { $0.releaseGlobally() }
        boards = []
        super.tearDown()
    }

    private func makeBoard() -> NSPasteboard {
        let board = NSPasteboard.withUniqueName()
        boards.append(board)
        return board
    }

    private func item(_ parts: [(NSPasteboard.PasteboardType, Data)]) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        for (type, data) in parts { item.setData(data, forType: type) }
        return item
    }

    private let png = Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    private let rtf = Data("{\\rtf1 hello}".utf8)

    /// What the pasteboard holds, as (type, bytes) per item, to compare before and after.
    private func contents(of board: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (board.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        }
    }

    /// The paste, as the view model makes it, with the transcript written between snapshot and restore.
    private func paste(over board: NSPasteboard, snapshot: PasteboardSnapshot) -> Bool {
        board.clearContents()
        board.setString("the transcript", forType: .string)
        return snapshot.restore(to: board, ifChangeCountIs: board.changeCount)
    }

    func testAnEmptyPasteboardComesBackEmpty() {
        let board = makeBoard()
        let snapshot = PasteboardSnapshot.capture(from: board)
        guard case .empty = snapshot.content else { return XCTFail("expected .empty") }
        XCTAssertTrue(paste(over: board, snapshot: snapshot))
        XCTAssertTrue(board.pasteboardItems?.isEmpty ?? true, "the transcript is not left behind")
    }

    func testEveryItemAndEveryTypeComesBack() {
        let board = makeBoard()
        board.clearContents()
        board.writeObjects([
            item([(.png, png), (.string, Data("first".utf8)), (.rtf, rtf)]),
            item([(.string, Data("second".utf8))]),
        ])
        let before = contents(of: board)
        XCTAssertEqual(before.count, 2)

        let snapshot = PasteboardSnapshot.capture(from: board)
        XCTAssertTrue(paste(over: board, snapshot: snapshot))

        XCTAssertEqual(contents(of: board), before, "both items, every type, the same bytes")
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), "first")
    }

    func testAnImageOnlyClipboardIsNotReplacedByText() {
        let board = makeBoard()
        board.clearContents()
        board.setData(png, forType: .png)
        let snapshot = PasteboardSnapshot.capture(from: board)
        XCTAssertTrue(paste(over: board, snapshot: snapshot))
        XCTAssertEqual(board.data(forType: .png), png)
        XCTAssertNil(board.string(forType: .string), "the transcript must not stay")
    }

    func testNothingIsRestoredWhenThePersonCopiedInTheMeantime() {
        let board = makeBoard()
        board.clearContents()
        board.setString("before", forType: .string)
        let snapshot = PasteboardSnapshot.capture(from: board)
        board.clearContents()
        board.setString("the transcript", forType: .string)
        let ours = board.changeCount
        board.clearContents()
        board.setString("theirs", forType: .string)

        XCTAssertFalse(snapshot.restore(to: board, ifChangeCountIs: ours))
        XCTAssertEqual(board.string(forType: .string), "theirs")
    }

    func testOverTheByteLimitRestoresOnlyTheString() {
        let board = makeBoard()
        board.clearContents()
        board.writeObjects([item([(.png, png), (.string, Data("keep".utf8))])])
        let snapshot = PasteboardSnapshot.capture(from: board, maxBytes: 100)
        guard case .unrestorable(let string) = snapshot.content else { return XCTFail("expected .unrestorable") }
        XCTAssertEqual(string, "keep")
        XCTAssertTrue(paste(over: board, snapshot: snapshot))
        XCTAssertEqual(board.string(forType: .string), "keep")
        XCTAssertNil(board.data(forType: .png))
    }

    func testOverTheBudgetIsUnrestorableToo() {
        let board = makeBoard()
        board.clearContents()
        board.setString("keep", forType: .string)
        let snapshot = PasteboardSnapshot.capture(from: board, budget: .zero)
        guard case .unrestorable(let string) = snapshot.content else { return XCTFail("expected .unrestorable") }
        XCTAssertEqual(string, "keep")
    }

    func testUnrestorableWithNoStringClearsTheClipboard() {
        let board = makeBoard()
        board.clearContents()
        board.setData(png, forType: .png)
        let snapshot = PasteboardSnapshot.capture(from: board, maxBytes: 100)
        guard case .unrestorable(let string) = snapshot.content else { return XCTFail("expected .unrestorable") }
        XCTAssertNil(string)
        XCTAssertTrue(paste(over: board, snapshot: snapshot))
        XCTAssertTrue(board.pasteboardItems?.isEmpty ?? true, "cleared, and never left holding the transcript")
    }

    func testTheStringBacksUpAnItemListThePasteboardRefuses() {
        let board = makeBoard()
        board.clearContents()
        board.setString("transcript", forType: .string)
        let snapshot = PasteboardSnapshot(content: .items([[.init(type: .png, data: png)]], string: "fallback"))
        XCTAssertTrue(snapshot.restore(to: board, ifChangeCountIs: board.changeCount, write: { _ in false }))
        XCTAssertEqual(board.string(forType: .string), "fallback")
        XCTAssertNil(board.data(forType: .png))
    }

    /// 50 MB is under both limits, so the image comes back whole. The time is not measured here: a
    /// private pasteboard in this process hands back the same bytes without a copy, so a
    /// unit-test time says nothing. The cross-process time is in the PR body.
    func testA50MBImageIsSnapshottedWhole() {
        let board = makeBoard()
        let big = Data((0..<50_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        board.clearContents()
        board.setData(big, forType: .png)
        guard case .items(let items, _) = PasteboardSnapshot.capture(from: board).content
        else { return XCTFail("a 50 MB image is under both limits") }
        XCTAssertEqual(items.first?.first?.data, big)
    }
}
