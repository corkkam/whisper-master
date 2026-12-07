import AVFoundation
import XCTest

@testable import WhisperMaster

final class MeetingTranscriptTests: XCTestCase {
    func testOnlyNewConfirmedWordsBecomeASegment() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "hello everyone", from: .others, atMs: 12_000)
        transcript.ingest(confirmed: "hello everyone", from: .others, atMs: 13_000)
        transcript.ingest(confirmed: "hello everyone thanks for joining", from: .others, atMs: 24_000)
        XCTAssertEqual(transcript.segments.map(\.text), ["hello everyone", "thanks for joining"])
    }

    func testEachTrackIsDiffedOnItsOwn() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "can you hear me", from: .me, atMs: 11_000)
        transcript.ingest(confirmed: "yes loud and clear", from: .others, atMs: 12_000)
        transcript.ingest(confirmed: "can you hear me great let us start", from: .me, atMs: 23_000)
        XCTAssertEqual(transcript.segments.map(\.text),
                       ["can you hear me", "yes loud and clear", "great let us start"])
    }

    func testSpeakerLeakIntoTheMicIsDropped() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "the launch moves to next friday", from: .others, atMs: 30_000)
        // Laptop speakers: the mic hears the same sentence a window later.
        transcript.ingest(confirmed: "the launch moves to next friday", from: .me, atMs: 40_000)
        transcript.ingest(confirmed: "the launch moves to next friday okay that works for me", from: .me, atMs: 52_000)
        XCTAssertEqual(transcript.cleanedSegments.map(\.text),
                       ["the launch moves to next friday", "okay that works for me"])
    }

    func testTheSameWordsLongAfterAreNotEcho() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "let us ship it on friday", from: .others, atMs: 10_000)
        transcript.ingest(confirmed: "let us ship it on friday", from: .me, atMs: 300_000)
        XCTAssertEqual(transcript.cleanedSegments.count, 2)
    }

    // MARK: - The final text is aligned, not sliced by count

    // `stop()` rebuilds the final text from tokens rather than from the confirmed
    // track, so it can differ inside. A count slice then repeats or drops the tail.

    func testAFinalTextMissingAnEarlierWordKeepsTheWholeTail() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "so the plan is we ship the beta on friday", from: .others, atMs: 11_000)
        // "the" before "plan" is gone from the rebuild; the last words are new.
        transcript.ingest(confirmed: "so plan is we ship the beta on friday and the stable next week",
                          from: .others, atMs: 20_000)
        XCTAssertEqual(transcript.segments.map(\.text).last, "and the stable next week")
    }

    func testAFinalTextWithAnExtraEarlierWordDoesNotRepeatTheTail() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "so the plan is we ship the beta on friday", from: .others, atMs: 11_000)
        transcript.ingest(confirmed: "so uh the plan is we ship the beta on friday thanks",
                          from: .others, atMs: 20_000)
        XCTAssertEqual(transcript.segments.map(\.text), ["so the plan is we ship the beta on friday", "thanks"])
    }

    func testCaseAndPunctuationDoNotMakeWordsNew() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "hello everyone", from: .others, atMs: 11_000)
        transcript.ingest(confirmed: "Hello, everyone. Let's start", from: .others, atMs: 20_000)
        XCTAssertEqual(transcript.segments.map(\.text), ["hello everyone", "Let's start"])
    }

    func testAShorterFinalTextAddsNothing() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "we agreed to move the launch to friday", from: .me, atMs: 11_000)
        transcript.ingest(confirmed: "we agreed to move the launch", from: .me, atMs: 20_000)
        transcript.ingest(confirmed: "", from: .me, atMs: 21_000)
        XCTAssertEqual(transcript.segments.map(\.text), ["we agreed to move the launch to friday"])
    }

    // MARK: - The glossary fixes names in every line

    func testTheGlossaryFixesNamesInLiveLinesAndTheRenderedTranscript() {
        var transcript = MeetingTranscript()
        transcript.glossary = ["Lazur: laser", "NVIDIA"]
        transcript.ingest(confirmed: "the laser demo is ready", from: .others, atMs: 11_000)
        transcript.ingest(confirmed: "great the nvidia build too", from: .me, atMs: 12_000)
        transcript.ingest(confirmed: "the laser demo is ready and laser docs", from: .others, atMs: 22_000)
        XCTAssertEqual(transcript.cleanedSegments.map(\.text),
                       ["the Lazur demo is ready", "great the NVIDIA build too", "and Lazur docs"])
        XCTAssertEqual(transcript.rendered(), """
            [00:11] Others: the Lazur demo is ready

            [00:12] You: great the NVIDIA build too

            [00:22] Others: and Lazur docs
            """)
    }

    func testTheGlossaryDoesNotMoveTheSeam() {
        // The alias has two words and the term one, so a fixed line is shorter than the
        // raw text. The next update must still add only its new words.
        var transcript = MeetingTranscript()
        transcript.glossary = ["Typing.sucks: typing sucks"]
        transcript.ingest(confirmed: "welcome to typing sucks", from: .others, atMs: 11_000)
        transcript.ingest(confirmed: "welcome to typing sucks the demo starts now", from: .others, atMs: 22_000)
        XCTAssertEqual(transcript.segments.map(\.text), ["welcome to Typing.sucks", "the demo starts now"])
    }

    func testTheGlossaryFixesLinesReCutFromTheFinalText() {
        var transcript = MeetingTranscript()
        transcript.glossary = ["Lazur: laser"]
        transcript.ingest(confirmed: run(1, 20), from: .others, atMs: 12_000)
        // The live text missed a window, so the final text re-cuts the lines.
        transcript.ingest(confirmed: run(1, 20) + " " + run(37, 50), from: .others, atMs: 34_000)
        transcript.ingest(final: run(1, 30) + " laser " + run(31, 50), from: .others, atMs: 40_000)
        XCTAssertTrue(words(of: transcript, .others).contains("Lazur"))
        XCTAssertFalse(words(of: transcript, .others).contains("laser"))
    }

    func testAReCutKeepsEveryWordWhenTheGlossaryJoinsTwoWords() {
        var transcript = MeetingTranscript()
        transcript.glossary = ["Typing.sucks: typing sucks"]
        transcript.ingest(confirmed: run(1, 20), from: .others, atMs: 12_000)
        transcript.ingest(confirmed: run(1, 20) + " " + run(37, 50), from: .others, atMs: 34_000)
        transcript.ingest(final: run(1, 30) + " typing sucks " + run(31, 50), from: .others, atMs: 40_000)
        XCTAssertEqual(words(of: transcript, .others), run(1, 30) + " Typing.sucks " + run(31, 50))
    }

    func testALongCallWithALargeGlossaryStaysFast() {
        // Built per line, the patterns took 9.3 s at stop here (200 lines x 100 patterns, M4).
        var transcript = MeetingTranscript()
        transcript.glossary = (1...50).map { "Term\($0): alias\($0)" }
        var said = ""
        for line in 1...200 {
            said += " alias\(line % 50 + 1) w\(line)"
            transcript.ingest(confirmed: said, from: .others, atMs: line * 11_000)
        }
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            transcript.ingest(final: "missed " + run(1000, 1020) + said, from: .others, atMs: 2_300_000)
        }
        XCTAssertTrue(words(of: transcript, .others).hasPrefix("missed w1000"))
        XCTAssertTrue(words(of: transcript, .others).hasSuffix("Term1 w200"))
        XCTAssertLessThan(elapsed, .seconds(1))
    }

    func testNoGlossaryLeavesTheTextAlone() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "the laser demo is ready", from: .others, atMs: 11_000)
        XCTAssertEqual(transcript.segments.map(\.text), ["the laser demo is ready"])
    }

    // MARK: - Live text is every window, and the final text is the whole truth

    /// "w\(from) w\(from+1) ... w\(to)": every word is its own, so a repeat or a
    /// loss shows in the joined text.
    private func run(_ from: Int, _ to: Int) -> String {
        (from...to).map { "w\($0)" }.joined(separator: " ")
    }

    private func words(of transcript: MeetingTranscript, _ speaker: MeetingSpeaker) -> String {
        transcript.segments.filter { $0.speaker == speaker }.map(\.text).joined(separator: " ")
    }

    func testALoneFullStopDoesNotShiftTheSeam() {
        var transcript = MeetingTranscript()
        // A silent window decodes to ".". It is not a word, in the live text or the final.
        transcript.ingest(confirmed: "w1 w2 w3 .", from: .others, atMs: 12_000)
        transcript.ingest(confirmed: "w1 w2 w3 . .", from: .others, atMs: 23_000)
        transcript.ingest(confirmed: "w1 w2 w3 w4 w5", from: .others, atMs: 30_000)
        XCTAssertEqual(transcript.segments.map(\.text), ["w1 w2 w3", "w4 w5"])
    }

    func testAWindowThatDecodesToOnlyPunctuationAddsNothing() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: ".", from: .me, atMs: 12_000)
        XCTAssertTrue(transcript.isEmpty)
    }

    func testALateShorterCopyDoesNotMakeTheNextUpdateRepeatWords() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: run(1, 10), from: .others, atMs: 12_000)
        transcript.ingest(confirmed: run(1, 20), from: .others, atMs: 23_000)
        transcript.ingest(confirmed: run(1, 10), from: .others, atMs: 23_500)  // arrives late
        transcript.ingest(confirmed: run(1, 30), from: .others, atMs: 34_000)
        XCTAssertEqual(words(of: transcript, .others), run(1, 30))
    }

    func testContiguousLiveTextAndASlightlyDifferentFinalKeepEveryWordOnceInOrder() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: run(1, 15), from: .others, atMs: 12_000)
        transcript.ingest(confirmed: run(1, 30), from: .others, atMs: 23_000)
        // The rebuild lost "w5" and has a tail.
        let final = run(1, 40).replacingOccurrences(of: " w5 ", with: " ")
        transcript.ingest(final: final, from: .others, atMs: 40_000)
        XCTAssertEqual(words(of: transcript, .others), run(1, 40))
        XCTAssertEqual(transcript.segments.map(\.atMs), [12_000, 23_000, 40_000])
    }

    func testGappyLiveTextAndACompleteFinalLoseNoWords() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: run(1, 20), from: .others, atMs: 12_000)
        // The window with w21...w36 never reached the live text.
        transcript.ingest(confirmed: run(1, 20) + " " + run(37, 50), from: .others, atMs: 34_000)
        transcript.ingest(confirmed: "one more thing", from: .me, atMs: 35_000)
        transcript.ingest(final: run(1, 60), from: .others, atMs: 60_000)
        XCTAssertEqual(words(of: transcript, .others), run(1, 60))
        // The lines keep their own times, and the other track is untouched.
        XCTAssertEqual(transcript.segments.filter { $0.speaker == .others }.map(\.atMs), [12_000, 34_000])
        XCTAssertEqual(words(of: transcript, .me), "one more thing")
    }

    func testAFinalTextAfterNoLiveTextIsTheWholeTranscript() {
        var transcript = MeetingTranscript()
        transcript.ingest(final: run(1, 30), from: .others, atMs: 40_000)
        XCTAssertEqual(transcript.segments.map(\.text), [run(1, 30)])
    }

    func testRenderedJoinsTurnsAndLabelsSpeakers() {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "first part", from: .others, atMs: 5_000)
        transcript.ingest(confirmed: "first part second part", from: .others, atMs: 16_000)
        transcript.ingest(confirmed: "my answer", from: .me, atMs: 75_000)
        XCTAssertEqual(transcript.rendered(),
                       "[00:05] Others: first part second part\n\n[01:15] You: my answer")
        XCTAssertEqual(transcript.rendered(after: 20_000), "[01:15] You: my answer")
    }

    func testTimestampsPastAnHourShowHours() {
        XCTAssertEqual(MeetingTranscript.timestamp(3_725_000), "1:02:05")
    }
}

final class MeetingNotesGeneratorTests: XCTestCase {
    func testChunksSplitOnTurnsAndCapLongTurns() {
        let turn = { (n: Int) in (0..<n).map { "w\($0)" }.joined(separator: " ") }
        let transcript = [turn(400), turn(400), turn(1500)].joined(separator: "\n\n")
        let chunks = MeetingNotesGenerator.chunks(transcript, maxWords: 700)
        XCTAssertEqual(chunks.map { $0.split(whereSeparator: \.isWhitespace).count }, [400, 400, 700, 700, 100])
    }

    func testBulletsAreNormalisedAndEmptyOnesDropped() {
        XCTAssertEqual(MeetingNotesGenerator.bullets(in: "Here you go:\n* one\n• two\n- \n-three\n- four"),
                       ["- one", "- two", "- four"])
    }

    func testFinalNotesMapThenReduceAndKeepOwnNotesVerbatim() async {
        let calls = CallLog()
        let generator = MeetingNotesGenerator { user, system, _ in
            await calls.record(system)
            if system == MeetingNotesGenerator.reduceSystem { return "## Summary\nShipped." }
            return "- point from \(user.prefix(6))"
        }
        let transcript = (0..<3).map { "[00:0\($0)] Others: " + String(repeating: "word ", count: 500) }
            .joined(separator: "\n\n")
        let notes = await generator.finalNotes(transcript: transcript, ownNotes: "call Priya")
        XCTAssertEqual(notes, .notes("## Summary\nShipped.\n\n## My notes\ncall Priya"))
        let systems = await calls.systems
        XCTAssertEqual(systems.filter { $0 == MeetingNotesGenerator.chunkSystem }.count, 3)
        XCTAssertEqual(systems.last, MeetingNotesGenerator.reduceSystem)
    }

    func testAFailedReduceFallsBackToTheMapBullets() async {
        let generator = MeetingNotesGenerator { _, system, _ in
            system == MeetingNotesGenerator.reduceSystem ? nil : "- decided to ship"
        }
        let notes = await generator.finalNotes(transcript: "[00:01] You: we ship", ownNotes: "")
        XCTAssertEqual(notes, .notes("## Key points\n- decided to ship"))
    }

    func testNoModelOutputIsAFailure() async {
        let generator = MeetingNotesGenerator { _, _, _ in nil }
        let notes = await generator.finalNotes(transcript: "[00:01] You: hi", ownNotes: "")
        XCTAssertEqual(notes, .failed)
    }

    func testAModelThatFindsNothingToNoteIsNotAFailure() async {
        // Every chunk answers "-", as the chunk prompt asks for speech that makes no sense.
        let generator = MeetingNotesGenerator { _, _, _ in "-" }
        let notes = await generator.finalNotes(transcript: "[00:01] You: hi", ownNotes: "")
        XCTAssertEqual(notes, .nothingClear)
    }

    func testOneAnsweredChunkAmongFailedOnesIsNotAFailure() async {
        let calls = CallLog()
        let generator = MeetingNotesGenerator { _, _, _ in
            await calls.record("chunk")
            return await calls.systems.count == 1 ? "-" : nil
        }
        let transcript = (0..<2).map { "[00:0\($0)] Others: " + String(repeating: "word ", count: 500) }
            .joined(separator: "\n\n")
        let notes = await generator.finalNotes(transcript: transcript, ownNotes: "")
        XCTAssertEqual(notes, .nothingClear)
    }
}

private actor CallLog {
    private(set) var systems: [String] = []
    func record(_ system: String) { systems.append(system) }
}

final class MeetingAudioMixTests: XCTestCase {
    /// Two tracks of different length mix into one AAC file as long as the longer
    /// one, and the file plays back as 16 kHz mono.
    func testMixSumsTracksIntoOneFileAsLongAsTheLongest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func track(_ name: String, seconds: Double, value: Float) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let file = try AVAudioFile(forWriting: url, settings: MonoResampler.format.settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            let frames = AVAudioFrameCount(seconds * MonoResampler.sampleRate)
            let buffer = AVAudioPCMBuffer(pcmFormat: MonoResampler.format, frameCapacity: frames)!
            buffer.frameLength = frames
            for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = value * sin(Float(i) / 8) }
            try file.write(from: buffer)
            return url
        }
        let me = try track("me.caf", seconds: 1.5, value: 0.3)
        let others = try track("others.caf", seconds: 2.5, value: 0.3)
        let output = dir.appendingPathComponent("mix.m4a")

        let frames = try MeetingAudioRecorder.mix([me, others], to: output)
        XCTAssertEqual(frames, 40_000)
        let mixed = try AVAudioFile(forReading: output)
        XCTAssertEqual(mixed.fileFormat.channelCount, 1)
        XCTAssertEqual(mixed.fileFormat.sampleRate, 16_000)
        // AAC adds priming frames; the length is within a few packets.
        XCTAssertEqual(Double(mixed.length), 40_000, accuracy: 4_096)
    }
}
