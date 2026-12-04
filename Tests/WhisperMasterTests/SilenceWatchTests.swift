import XCTest

@testable import WhisperMaster

/// The pure half of "the microphone sent only silence": when it fires, what ends it,
/// and which note an empty session gets. The view model's use of it is in
/// `MicFailureStatesTests`.
final class SilenceWatchTests: XCTestCase {
    private let silent: Float = 0

    // MARK: Firing

    func testItDoesNotFireBeforeTwoSeconds() {
        var watch = SilenceWatch()
        XCTAssertFalse(watch.observe(level: silent, at: 10))
        XCTAssertFalse(watch.observe(level: silent, at: 11.99))
        XCTAssertFalse(watch.isFiring)
    }

    func testItFiresOnceTwoSecondsAfterTheFirstMeasuredBuffer() {
        var watch = SilenceWatch()
        watch.observe(level: silent, at: 10)
        XCTAssertTrue(watch.observe(level: silent, at: 12), "the limit itself fires")
        XCTAssertTrue(watch.isFiring)
        XCTAssertFalse(watch.observe(level: silent, at: 12.5), "it reports the change once")
        XCTAssertTrue(watch.isFiring)
    }

    func testBuffersThatWereNotMeasuredNeitherStartTheClockNorEndTheWatch() {
        var watch = SilenceWatch()
        for t in stride(from: 0.0, through: 5.0, by: 0.5) { watch.observe(level: nil, at: t) }
        XCTAssertFalse(watch.isFiring, "five seconds of unmeasured buffers is not silence")
        watch.observe(level: silent, at: 6)
        XCTAssertFalse(watch.observe(level: silent, at: 7.9))
        XCTAssertTrue(watch.observe(level: silent, at: 8), "counted from the first measured buffer")
        XCTAssertFalse(watch.observe(level: nil, at: 9), "nil changes nothing once it fires")
        XCTAssertTrue(watch.isFiring)
    }

    func testTheThresholdIsInclusive() {
        var atLimit = SilenceWatch()
        atLimit.observe(level: SilenceWatch.silentLevel, at: 0)
        XCTAssertTrue(atLimit.observe(level: SilenceWatch.silentLevel, at: 2), "at the limit is silent")
        XCTAssertFalse(atLimit.heardSound)

        var above = SilenceWatch()
        above.observe(level: SilenceWatch.silentLevel.nextUp, at: 0)
        XCTAssertTrue(above.heardSound, "one step above is sound")
        XCTAssertFalse(above.observe(level: silent, at: 5), "the watch is over")
    }

    // MARK: Sound ends it

    func testSoundBeforeTheLimitMeansItNeverFires() {
        var watch = SilenceWatch()
        watch.observe(level: silent, at: 0)
        watch.observe(level: 0.02, at: 1)
        XCTAssertTrue(watch.heardSound)
        XCTAssertFalse(watch.observe(level: silent, at: 30))
        XCTAssertFalse(watch.isFiring)
    }

    func testSoundAfterItFiredClearsItAtOnceAndItStaysOver() {
        var watch = SilenceWatch()
        watch.observe(level: silent, at: 0)
        XCTAssertTrue(watch.observe(level: silent, at: 2))
        XCTAssertTrue(watch.observe(level: 0.3, at: 2.1), "the clearing is a change")
        XCTAssertFalse(watch.isFiring)
        XCTAssertFalse(watch.observe(level: silent, at: 60), "silence after sound is a pause")
        XCTAssertFalse(watch.isFiring)
    }

    // MARK: The empty end

    func testAMicrophoneStillSilentAtTheEndSaysNoSound() {
        var watch = SilenceWatch()
        watch.observe(level: silent, at: 0)
        watch.observe(level: silent, at: 2)
        XCTAssertEqual(watch.emptyEnd(sessionDuration: 2.5), .noSound)
        XCTAssertEqual(watch.emptyEnd(sessionDuration: 0.1), .noSound, "the watch decides, not the length")
    }

    func testSoundWithNoWordsAfterARealHoldSaysHeardNothing() {
        var watch = SilenceWatch()
        watch.observe(level: 0.1, at: 0)
        XCTAssertEqual(watch.emptyEnd(sessionDuration: 1.51), .heardNothing)
        XCTAssertEqual(watch.emptyEnd(sessionDuration: 1.5), .nothing, "over 1.5 s, not at it")
        XCTAssertEqual(watch.emptyEnd(sessionDuration: 0.4), .nothing)
    }

    func testAMicrophoneThatCameBackAfterGoingQuietIsHeardNothing() {
        var watch = SilenceWatch()
        watch.observe(level: silent, at: 0)
        watch.observe(level: silent, at: 2)
        watch.observe(level: 0.1, at: 3)
        XCTAssertEqual(watch.emptyEnd(sessionDuration: 4), .heardNothing)
    }

    func testAnUnmeasuredOrTooShortSessionSaysNothing() {
        var watch = SilenceWatch()
        XCTAssertEqual(watch.emptyEnd(sessionDuration: 10), .nothing)
        watch.observe(level: silent, at: 0)
        watch.observe(level: silent, at: 1.9)
        XCTAssertEqual(watch.emptyEnd(sessionDuration: 1.9), .nothing, "silent, but not for two seconds")
    }

    // MARK: The words

    func testTheHeadlineNamesTheDevice() {
        XCTAssertEqual(SilenceWatch.headline(forInputNamed: "AirPods Pro"), "No sound from AirPods Pro")
    }

    func testALongNameIsCutToEighteenCharacters() {
        let name = "MacBook Pro Microphone"
        let line = SilenceWatch.headline(forInputNamed: name)
        XCTAssertEqual(line, "No sound from MacBook Pro Micro\u{2026}")
        XCTAssertEqual(line.dropFirst("No sound from ".count).count, SilenceWatch.nameLimit)
        XCTAssertEqual(
            SilenceWatch.headline(forInputNamed: "Eighteen chars abc"), "No sound from Eighteen chars abc",
            "exactly 18 is kept whole")
    }

    func testADeviceWithNoReadableNameIsTheMicrophone() {
        XCTAssertEqual(SilenceWatch.headline(forInputNamed: "unknown"), "No sound from the microphone")
        XCTAssertEqual(SilenceWatch.headline(forInputNamed: "  "), "No sound from the microphone")
    }
}
