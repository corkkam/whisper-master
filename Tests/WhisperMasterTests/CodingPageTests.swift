import XCTest
@testable import WhisperMaster

final class CodingPageTests: XCTestCase {
    func testTheCodingTabNeverFallsToShedsNotRunningPage() {
        XCTAssertEqual(CodingPage.pick(shedAvailable: true, crewAvailable: true), .shed)
        XCTAssertEqual(CodingPage.pick(shedAvailable: true, crewAvailable: false), .shed)
        XCTAssertEqual(CodingPage.pick(shedAvailable: false, crewAvailable: true), .crew)
        XCTAssertEqual(CodingPage.pick(shedAvailable: false, crewAvailable: false), .setup)
    }
}
