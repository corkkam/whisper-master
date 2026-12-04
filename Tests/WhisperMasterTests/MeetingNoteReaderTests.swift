import XCTest

@testable import WhisperMaster

/// `MeetingNoteReader`: how a meeting note is told, read, edited and copied. Every fixture
/// body comes from the real writers (`finalBody`, `placeholderBody`, ...), so a change to one
/// of them that the reader no longer understands fails here.
final class MeetingNoteReaderTests: XCTestCase {
    typealias Reader = MeetingNoteReader
    typealias Generator = MeetingNotesGenerator

    private let saved = "The transcript and recording are saved on the Mac that recorded this meeting."
    private let savedNoAudio = "The transcript is saved on the Mac that recorded this meeting."
    private let turn = "[00:05] You: hello there"

    private func note(_ body: String, transcript: String? = "[00:05] You: hello there",
                      audio: NoteAudio? = nil, id: UUID = UUID()) -> Note {
        Note(id: id, title: "Weekly sync", body: body, transcript: transcript, audio: audio)
    }

    private func state(_ body: String, transcript: String? = "[00:05] You: hello there",
                       audio: NoteAudio? = nil, inFlight: Bool = false,
                       model: Bool = true) -> Reader.State {
        let note = note(body, transcript: transcript, audio: audio)
        return Reader.state(of: note, inFlight: inFlight ? [note.id] : [], modelInstalled: model)
    }

    /// The written body of a meeting, as 1.5.0 files it, with and without the warning and own notes.
    private func writtenBodies() -> [(body: String, warning: Bool, own: Bool)] {
        var out: [(String, Bool, Bool)] = []
        for warning in [false, true] {
            for own in [false, true] {
                let notes = Generator.appendingOwnNotes(
                    "## Summary\nShipped.\n\n## Decisions\n- None\n\n## Action items\n- [ ] Priya: send the deck\n\n## Key points\n- Beta is out",
                    own ? "call Priya" : "")
                out.append((Generator.finalBody(notes: notes, warning: warning ? Generator.lowConfidenceNotice : nil),
                            warning, own))
            }
        }
        return out
    }

    // MARK: - Frozen strings

    /// These strings sit in synced note bodies. A reworded one turns every old note into plain
    /// text, so each is written out here, not read from the constant.
    func testTheFrozenStringsAreLiteral() {
        XCTAssertEqual(Generator.lowConfidenceNotice,
                       "The speech was hard to recognise. Check the transcript on the Mac that recorded this meeting before you rely on these notes.")
        XCTAssertEqual(Generator.shortTranscriptNotice, "Too little speech was recognised to write notes.")
        XCTAssertEqual(Generator.notesFailedNotice, "Notes could not be written.")
        XCTAssertEqual(Generator.nothingClearNotice, "Nothing in the speech was clear enough to note.")
        XCTAssertEqual(Generator.notesFooter, "Written by the on-device model from speech recognition.")
        XCTAssertEqual(Generator.ownNotesHeading, "## My notes")
        XCTAssertEqual(Generator.noSpeechNotice, "No speech was transcribed. The recording is saved.")
        XCTAssertEqual(Generator.writingNotice, "Writing notes...")
        XCTAssertEqual(Generator.noModelNotice,
                       "Transcript and recording saved. Install the assistant model in Settings to get meeting notes.")
        XCTAssertEqual(Generator.savedNotice(hasAudio: true), saved)
        XCTAssertEqual(Generator.savedNotice(hasAudio: false), savedNoAudio)
    }

    func testThePlaceholderBodyIsTheThreeConstants() {
        XCTAssertEqual(MeetingController.placeholderBody(hasModel: true, transcriptEmpty: true, ownNotes: ""),
                       "No speech was transcribed. The recording is saved.")
        XCTAssertEqual(MeetingController.placeholderBody(hasModel: true, transcriptEmpty: false, ownNotes: ""),
                       "Writing notes...")
        XCTAssertEqual(MeetingController.placeholderBody(hasModel: false, transcriptEmpty: false, ownNotes: "x"),
                       "Transcript and recording saved. Install the assistant model in Settings to get meeting notes.\n\n## My notes\nx")
    }

    // MARK: - Sections

    func testASectionStartsAtEachHeadingAndKeepsItsLineIndexes() {
        let body = "Lead line\n\n## Summary\nShipped.\n\n## Action items\n- [ ] Priya\n\n## Weekly risks\n- slip"
        let sections = Reader.sections(of: body)
        XCTAssertEqual(sections.map(\.heading), [nil, "Summary", "Action items", "Weekly risks"])
        XCTAssertEqual(sections.map(\.headingIndex), [nil, 2, 5, 8])
        XCTAssertEqual(sections[0].lines.map(\.text), ["Lead line", ""])
        XCTAssertEqual(sections[2].lines.first, Reader.Line(index: 6, text: "- [ ] Priya", isFooter: false))
        XCTAssertTrue(sections[2].isActionItems)
        XCTAssertFalse(sections[1].isActionItems)
    }

    func testABodyWithNoHeadingIsOneBlock() {
        let sections = Reader.sections(of: "just words\nand more words")
        XCTAssertEqual(sections.count, 1)
        XCTAssertNil(sections[0].heading)
        XCTAssertEqual(sections[0].lines.map(\.text), ["just words", "and more words"])
    }

    func testEverythingAfterTheLastMyNotesHeadingIsOneVerbatimBlock() throws {
        let body = "## Summary\nShipped.\n\n## My notes\n## Questions\n- [ ] typed task\n## Action items\n- [ ] typed too"
        let sections = Reader.sections(of: body)
        XCTAssertEqual(sections.map(\.heading), ["Summary", "My notes"])
        let own = try XCTUnwrap(sections.last)
        XCTAssertTrue(own.isOwnNotes)
        XCTAssertEqual(own.lines.map(\.text), ["## Questions", "- [ ] typed task", "## Action items", "- [ ] typed too"])
        XCTAssertFalse(own.isActionItems, "a typed Action items heading is plain text")
    }

    func testTheFooterIsAWholeLineAboveMyNotesOrAtTheEnd() {
        for (body, _, own) in writtenBodies() {
            let footers = Reader.sections(of: body).flatMap(\.lines).filter(\.isFooter)
            XCTAssertEqual(footers.map(\.text), [Generator.notesFooter], "own notes: \(own)")
        }
        // Pasted into the middle, or into the typed block, it is only text.
        let middle = "## Summary\n\(Generator.notesFooter)\nmore\n\n## Key points\n- a"
        XCTAssertTrue(Reader.sections(of: middle).flatMap(\.lines).allSatisfy { !$0.isFooter })
        let typed = "## Summary\nShipped.\n\n## My notes\n\(Generator.notesFooter)"
        XCTAssertTrue(Reader.sections(of: typed).flatMap(\.lines).allSatisfy { !$0.isFooter })
        XCTAssertTrue(Reader.sections(of: "x \(Generator.notesFooter)").flatMap(\.lines).allSatisfy { !$0.isFooter },
                      "the footer is the whole line")
    }

    /// The reader never hides a line: the lines of every section, with the heading lines, are the body.
    func testHostileBodiesLoseNoLine() {
        let bodies = [
            "",
            "Sure! Here are the notes:\n## Summary\nShipped.",
            "**Summary**\nShipped.\n**Action items**\n- [ ] Priya",
            "## summary\nlower case\n## ACTION ITEMS\n- [ ] shouting",
            "## Action items\n- [ ] first\n## Summary\nlate",
            "free text from a person\n\n\n\n# Title\n#tag\n####### seven",
            "## Summary\nx\n\n## My notes\n## Questions\n- [ ] typed\n\n## My notes\nlast",
            "## My notes\nno blank line before it",
        ] + writtenBodies().map(\.body)
        for body in bodies {
            let sections = Reader.sections(of: body)
            var seen: [Int: String] = [:]
            for section in sections {
                if let index = section.headingIndex { seen[index] = "heading" }
                for line in section.lines { seen[line.index] = line.text }
            }
            let lines = body.components(separatedBy: "\n")
            XCTAssertEqual(Set(seen.keys), Set(lines.indices), body)
            for (index, text) in seen where text != "heading" { XCTAssertEqual(lines[index], text) }
        }
    }

    func testOnlyTheExactActionItemsHeadingCounts() {
        let body = "## action items\n- [ ] a\n## Action items\n- [ ] b\n**Action items**\n- [ ] c"
        let counted = Reader.sections(of: body).filter(\.isActionItems).flatMap(\.lines).map(\.text)
        XCTAssertEqual(counted, ["- [ ] b", "**Action items**", "- [ ] c"],
                       "a bold line is not a heading, so it stays in the section above")
    }

    // MARK: - Line-exact edits

    private let editable = """
        ## Summary
        Shipped.

        ## Action items
        - [ ] Priya: send the deck
          - [X] Sam: book the room

        ## Key points
        - [ ] a task-shaped key point

        Written by the on-device model from speech recognition.

        ## My notes
        ## Action items
        - [ ] typed task
        """

    private func lineIndex(_ text: String) -> Int {
        editable.components(separatedBy: "\n").firstIndex(of: text)!
    }

    func testATickChangesExactlyOneLine() {
        let line = lineIndex("- [ ] Priya: send the deck")
        let ticked = Reader.tick(body: editable, line: line, expected: "- [ ] Priya: send the deck")
        var expected = editable.components(separatedBy: "\n")
        expected[line] = "- [x] Priya: send the deck"
        XCTAssertEqual(ticked.components(separatedBy: "\n"), expected)
        // And back, for an upper-case box with leading spaces.
        let sam = lineIndex("  - [X] Sam: book the room")
        XCTAssertEqual(Reader.tick(body: editable, line: sam, expected: "  - [X] Sam: book the room")
            .components(separatedBy: "\n")[sam], "  - [ ] Sam: book the room")
    }

    func testATickWithAStaleLineChangesNothing() {
        let line = lineIndex("- [ ] Priya: send the deck")
        XCTAssertEqual(Reader.tick(body: editable, line: line, expected: "- [ ] Priya: send the slides"), editable)
        XCTAssertEqual(Reader.tick(body: editable, line: line + 1, expected: "- [ ] Priya: send the deck"), editable,
                       "the text is right but the index moved")
        XCTAssertEqual(Reader.tick(body: editable, line: -1, expected: "x"), editable)
        XCTAssertEqual(Reader.tick(body: editable, line: 999, expected: "x"), editable)
    }

    func testATickOutsideActionItemsOrOnANonTaskChangesNothing() {
        for text in ["- [ ] a task-shaped key point", "- [ ] typed task", "Shipped.", "## Action items"] {
            let line = editable.components(separatedBy: "\n").lastIndex(of: text)!
            XCTAssertEqual(Reader.tick(body: editable, line: line, expected: text), editable, text)
        }
    }

    func testReplacingOwnNotesChangesOnlyTheTextAfterTheLastHeading() {
        let replaced = Reader.replacingOwnNotes(body: editable, with: "new text\n- [ ] kept as typed")
        let head = "## My notes\n"
        XCTAssertEqual(replaced.components(separatedBy: head).dropLast().joined(separator: head),
                       editable.components(separatedBy: head).dropLast().joined(separator: head))
        XCTAssertEqual(Generator.ownNotesBlock(in: replaced), "new text\n- [ ] kept as typed",
                       "the reader and the second write find the same block")
    }

    func testReplacingOwnNotesAddsTheHeadingOnlyWhenThereIsText() {
        XCTAssertEqual(Reader.replacingOwnNotes(body: "## Summary\nx", with: ""), "## Summary\nx")
        let added = Reader.replacingOwnNotes(body: "## Summary\nx", with: "call Priya")
        XCTAssertEqual(added, "## Summary\nx\n\n## My notes\ncall Priya")
        XCTAssertEqual(Generator.ownNotesBlock(in: added), "call Priya")
        let cleared = Reader.replacingOwnNotes(body: added, with: "")
        XCTAssertEqual(cleared, "## Summary\nx\n\n## My notes\n")
        XCTAssertEqual(Reader.replacingOwnNotes(body: cleared, with: "again"), "## Summary\nx\n\n## My notes\nagain")
    }

    func testTheOwnNotesBoundaryMatchesTheSecondWrite() {
        let bodies = ["x\n\n## My notes\na\n\n## My notes\nb\nc", "x\n\n## My notes", "## My notes\nz", "x\n## My notes\nz",
                      "x\n\n## My notes\n"] + writtenBodies().map(\.body)
        for body in bodies {
            let own = Reader.sections(of: body).first(where: \.isOwnNotes)
                .map { $0.lines.map(\.text).joined(separator: "\n") } ?? ""
            XCTAssertEqual(own, Generator.ownNotesBlock(in: body), body)
        }
    }

    // MARK: - Transcript

    private func rendered() -> String {
        var transcript = MeetingTranscript()
        transcript.ingest(confirmed: "can you hear me", from: .me, atMs: 5_000)
        transcript.ingest(confirmed: "yes loud and clear", from: .others, atMs: 63_000)
        transcript.ingest(confirmed: "can you hear me let us start with the budget", from: .me, atMs: 3_723_000)
        return transcript.rendered()
    }

    func testTurnsRoundTripWhatTheTranscriptRenders() {
        let turns = Reader.turns(of: rendered())
        XCTAssertEqual(turns.map(\.speaker), [.me, .others, .me])
        XCTAssertEqual(turns.map(\.seconds), [5, 63, 3_723], "1:02:03 reads as an hour and more")
        XCTAssertEqual(turns.map(\.text), ["can you hear me", "yes loud and clear", "let us start with the budget"])
        XCTAssertEqual(turns.map(\.index), [0, 1, 2])
    }

    func testAParagraphWithNoHeaderIsAPlainTurnThatKeepsItsText() {
        let transcript = "[00:05] You: hello\n\nstray words from an older note\n\n[0:07] Others: bad stamp\n\n[12:] You: nope"
        let turns = Reader.turns(of: transcript)
        XCTAssertEqual(turns.count, 4)
        XCTAssertEqual(turns[0].speaker, .me)
        for plain in turns[1...] {
            XCTAssertNil(plain.speaker)
            XCTAssertNil(plain.seconds)
        }
        XCTAssertEqual(turns[1].text, "stray words from an older note")
        XCTAssertEqual(turns[2].text, "[0:07] Others: bad stamp", "the whole paragraph, nothing hidden")
        XCTAssertTrue(Reader.turns(of: "").isEmpty)
        XCTAssertTrue(Reader.turns(of: " \n\n ").isEmpty)
    }

    func testALongTurnSplitsAtSentenceEndsAndLosesNoWord() {
        let sentence = "We looked at the numbers for the quarter and agreed on the plan."
        let text = Array(repeating: sentence, count: 10_000 / 13).joined(separator: " ")
        let long = Reader.Turn(index: 0, speaker: .others, seconds: 10, text: text)
        let rows = Reader.displayRows(of: long)
        XCTAssertGreaterThan(rows.count, 50)
        XCTAssertEqual(rows.joined(separator: " "), text)
        for row in rows.dropLast() {
            let words = row.split(separator: " ").count
            XCTAssertTrue((Reader.rowWords...Reader.rowWords + 13).contains(words), "\(words)")
            XCTAssertTrue(row.hasSuffix("."))
        }
    }

    func testAFiftyThousandCharacterTurnWithNoPunctuationStillSplits() {
        let text = Array(repeating: "word", count: 10_000).joined(separator: " ")
        let rows = Reader.displayRows(of: Reader.Turn(index: 0, speaker: nil, seconds: nil, text: text))
        XCTAssertGreaterThan(rows.count, 50)
        XCTAssertLessThanOrEqual(rows.map { $0.split(separator: " ").count }.max() ?? 0, 180)
        XCTAssertEqual(rows.joined(separator: " "), text)
    }

    func testAShortTurnIsOneRowAsWritten() {
        let short = Reader.Turn(index: 0, speaker: nil, seconds: nil, text: "two  spaces\nand a newline")
        XCTAssertEqual(Reader.displayRows(of: short), ["two  spaces\nand a newline"])
    }

    func testASeekLandsEarlierAndATurnStampedAtTheStopOffersNone() {
        let at = Reader.Turn(index: 0, speaker: .me, seconds: 100, text: "x")
        XCTAssertEqual(Reader.seekTime(for: at, duration: 600), 100 - Reader.seekLead)
        let early = Reader.Turn(index: 0, speaker: .me, seconds: 5, text: "x")
        XCTAssertEqual(Reader.seekTime(for: early, duration: 600), 0, "never before the start")
        let stop = Reader.Turn(index: 0, speaker: .others, seconds: 599, text: "x")
        XCTAssertNil(Reader.seekTime(for: stop, duration: 600), "stamped at the stop time")
        let plain = Reader.Turn(index: 0, speaker: nil, seconds: nil, text: "x")
        XCTAssertNil(Reader.seekTime(for: plain, duration: 600))
    }

    // MARK: - State

    func testAWrittenNoteIsWrittenWithTheWarningFlag() {
        for (body, warning, _) in writtenBodies() {
            let result = state(body)
            XCTAssertEqual(result, Reader.State(kind: .written, lowConfidence: warning, recordedElsewhere: false))
            XCTAssertEqual(state(body, inFlight: true).kind, .writing, "a rewrite in flight")
        }
        let fallback = Generator.finalBody(notes: Generator.fallbackNotes(["- a"]), warning: nil)
        XCTAssertEqual(state(fallback).kind, .written)
        XCTAssertEqual(Reader.sections(of: fallback).compactMap(\.heading), ["Key points"])
    }

    func testThePlaceholderIsWritingWhileAPassRunsAndInterruptedWhenNoneDoes() {
        for own in ["", "call Priya"] {
            let body = MeetingController.placeholderBody(hasModel: true, transcriptEmpty: false, ownNotes: own)
            XCTAssertEqual(state(body, inFlight: true).kind, .writing)
            XCTAssertEqual(state(body).kind, .interrupted)
            XCTAssertEqual(state(body, model: false).kind, .noModel, "nothing to write with")
        }
    }

    func testAPlaceholderWithNoTranscriptIsRecordedElsewhereAndNeverInterrupted() {
        let body = MeetingController.placeholderBody(hasModel: true, transcriptEmpty: false, ownNotes: "")
        let pulled = state(body, transcript: nil)
        XCTAssertEqual(pulled, Reader.State(kind: .writing, lowConfidence: false, recordedElsewhere: true))
        // A recording on this Mac, with no transcript, is not "recorded elsewhere".
        let audio = NoteAudio(fileName: "x.m4a", durationMs: 1)
        XCTAssertFalse(state(body, transcript: nil, audio: audio).recordedElsewhere)
        let noModel = MeetingController.placeholderBody(hasModel: false, transcriptEmpty: false, ownNotes: "")
        XCTAssertEqual(state(noModel, transcript: nil),
                       Reader.State(kind: .noModel, lowConfidence: false, recordedElsewhere: true))
    }

    func testTheNoModelPlaceholderIsWritableOnceTheModelIsThere() {
        let body = MeetingController.placeholderBody(hasModel: false, transcriptEmpty: false, ownNotes: "")
        XCTAssertEqual(state(body, model: false).kind, .noModel)
        XCTAssertEqual(state(body, model: true).kind, .interrupted)
        XCTAssertEqual(state(body, inFlight: true).kind, .writing)
    }

    func testTheUnwrittenBodiesEachReadAsTheirOwnState() {
        let empty = MeetingController.placeholderBody(hasModel: true, transcriptEmpty: true, ownNotes: "")
        XCTAssertEqual(state(empty, transcript: nil).kind, .noSpeech)
        for hasAudio in [true, false] {
            for own in ["", "call Priya"] {
                XCTAssertEqual(state(Generator.shortTranscriptBody(ownNotes: own, hasAudio: hasAudio)).kind, .tooShort)
                for warning in [nil, Generator.lowConfidenceNotice] {
                    let failed = state(Generator.notesFailedBody(ownNotes: own, warning: warning, hasAudio: hasAudio))
                    XCTAssertEqual(failed, Reader.State(kind: .failed, lowConfidence: warning != nil, recordedElsewhere: false))
                    let clear = state(Generator.nothingClearBody(ownNotes: own, warning: warning, hasAudio: hasAudio))
                    XCTAssertEqual(clear, Reader.State(kind: .nothingClear, lowConfidence: warning != nil, recordedElsewhere: false))
                }
            }
        }
    }

    func testANoticeMatchesOnlyAsAWholeLineAtTheStart() {
        // The notice mid-body, or inside another sentence, or typed after other text, is a written note.
        for body in ["## Summary\nWriting notes...", "Writing notes... and more", "I typed first\nWriting notes...",
                     "Notes could not be written.", "\(Generator.notesFailedNotice) \(saved) extra",
                     "## Summary\n\(Generator.nothingClearNotice) \(saved)"] {
            XCTAssertEqual(state(body).kind, .written, body)
        }
        // A blank line first is fine, and a typed line after the notice does not break the match.
        XCTAssertEqual(state("\n\nWriting notes...\nmore").kind, .interrupted)
    }

    // MARK: - Is it a meeting note

    func testAMeetingNoteIsToldByThreeSignals() {
        let m4a = NoteAudio(fileName: "\(UUID().uuidString).m4a", durationMs: 60_000)
        let wav = NoteAudio(fileName: "\(UUID().uuidString).wav", durationMs: 4_000)
        // 1. The recording.
        XCTAssertTrue(Reader.isMeetingNote(Note(title: "Weekly sync", audio: m4a)))
        XCTAssertFalse(Reader.isMeetingNote(Note(title: "Dictated", audio: wav)), "a dictated note's recording is a WAV")
        XCTAssertFalse(Reader.isMeetingNote(Note(title: "Typed")))
        // 2. A transcript that starts with a turn header: a failed mix keeps it.
        XCTAssertTrue(Reader.isMeetingNote(Note(body: "typed", transcript: rendered())))
        XCTAssertTrue(Reader.isMeetingNote(Note(body: "typed", transcript: "\n [1:02:03] Others: late start")))
        XCTAssertFalse(Reader.isMeetingNote(Note(body: "typed", transcript: "take a note to buy oat milk")))
        XCTAssertFalse(Reader.isMeetingNote(Note(body: "typed", transcript: "[00:05] Someone: not a speaker")))
        // 3. A frozen line in the body: a note synced from another Mac has neither of the above.
        for (body, _, _) in writtenBodies() {
            XCTAssertTrue(Reader.isMeetingNote(Note(body: body)), body)
        }
        XCTAssertTrue(Reader.isMeetingNote(Note(body: Generator.shortTranscriptBody(ownNotes: "", hasAudio: true))))
        XCTAssertTrue(Reader.isMeetingNote(Note(body: Generator.notesFailedBody(ownNotes: "", warning: nil, hasAudio: false))))
        XCTAssertTrue(Reader.isMeetingNote(Note(body: Generator.nothingClearBody(
            ownNotes: "x", warning: Generator.lowConfidenceNotice, hasAudio: true))))
        for hasModel in [true, false] {
            for empty in [true, false] {
                XCTAssertTrue(Reader.isMeetingNote(Note(body: MeetingController.placeholderBody(
                    hasModel: hasModel, transcriptEmpty: empty, ownNotes: "call Priya"))))
            }
        }
        XCTAssertTrue(Reader.isMeetingNote(Note(body: "## Key points\n- a\n\n\(Generator.notesFooter)\n")))
    }

    func testATypedNoteWithTheFrozenWordsElsewhereIsNotAMeetingNote() {
        let typed = [
            "Remember: Writing notes... later",
            "Todo\nWriting notes...",
            "\(Generator.notesFooter) is what the app writes",
            "\(Generator.notesFooter)\nthen my own text",
            "a line\n\(Generator.notesFooter)\nanother line",
            "Summary\n\n## My notes\n\(Generator.notesFooter)",
            "Summary\n\n## My notes\n\(Generator.noModelNotice)",
            "I typed: \(Generator.lowConfidenceNotice)",
            "# of items\n- [ ] one",
            "",
        ]
        for body in typed { XCTAssertFalse(Reader.isMeetingNote(Note(body: body)), body) }
    }

    // MARK: - Copy

    func testCopySummaryReadsAsPlainText() {
        let body = Generator.finalBody(
            notes: Generator.appendingOwnNotes(
                "## Summary\nShipped.\n\n## Decisions\n- None\n\n## Action items\n- [ ] Priya: send the deck\n- [x] Sam: book the room\n\n## Key points\n- Beta is out",
                "call Priya\n## Questions\n- [ ] typed"),
            warning: Generator.lowConfidenceNotice)
        XCTAssertEqual(Reader.copyText(of: body), """
            \(Generator.lowConfidenceNotice)

            Summary
            Shipped.

            Action items
            - Priya: send the deck
            - Sam: book the room

            Key points
            - Beta is out

            My notes
            call Priya
            ## Questions
            - [ ] typed
            """)
        let text = Reader.copyText(of: body)
        XCTAssertFalse(text.contains("- None"))
        XCTAssertFalse(text.contains(Generator.notesFooter))
        XCTAssertFalse(text.contains("## Summary"))
        XCTAssertFalse(text.contains("[x]"))
    }

    func testCopyAllAsMarkdownIsTheBodyAndCopySummaryOfAPlainBodyKeepsItsWords() {
        XCTAssertEqual(Reader.copyText(of: "just words\n\n\n- a bullet"), "just words\n\n- a bullet")
        XCTAssertEqual(Reader.copyText(of: ""), "")
        XCTAssertEqual(Reader.copyText(of: "## Decisions\n- None"), "")
    }

    // MARK: - Progress

    func testProgressNeverReadsPartZeroOrPastTheTotal() {
        XCTAssertEqual(Reader.progressLabel(index: 0, total: 4), "part 1 of 4")
        XCTAssertEqual(Reader.progressLabel(index: 3, total: 4), "part 4 of 4")
        XCTAssertEqual(Reader.progressLabel(index: 4, total: 4), "part 4 of 4")
        XCTAssertEqual(Reader.progressLabel(index: 9, total: 4), "part 4 of 4")
        XCTAssertEqual(Reader.progressLabel(index: -1, total: 4), "part 1 of 4")
        XCTAssertEqual(Reader.progressLabel(index: 0, total: 0), "part 1 of 1")
    }

    /// `finalNotes` reports a 0-based index and the chunk count plus one as the total.
    func testFinalNotesReportsAZeroBasedIndexAndOneMoreThanTheChunks() async {
        let calls = Collector()
        let generator = Generator(generate: { _, system, _ in
            system == Generator.reduceSystem ? "## Summary\nDone." : "- a point"
        })
        let transcript = Array(repeating: "[00:01] You: " + Array(repeating: "word", count: 400).joined(separator: " "),
                               count: 3).joined(separator: "\n\n")
        let chunks = Generator.chunks(transcript).count
        _ = await generator.finalNotes(transcript: transcript, ownNotes: "", progress: { index, total in
            calls.add(index, total)
        })
        XCTAssertGreaterThan(chunks, 1)
        XCTAssertEqual(calls.totals, Set([chunks + 1]))
        XCTAssertEqual(calls.indexes, Array(0...chunks))
        XCTAssertEqual(calls.indexes.map { Reader.progressLabel(index: $0, total: chunks + 1) }.last,
                       "part \(chunks + 1) of \(chunks + 1)")
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var pairs: [(Int, Int)] = []
        func add(_ index: Int, _ total: Int) { lock.lock(); pairs.append((index, total)); lock.unlock() }
        var indexes: [Int] { pairs.map(\.0) }
        var totals: Set<Int> { Set(pairs.map(\.1)) }
    }

    // MARK: - Format lock

    private func encodedKeys(_ value: some Encodable) throws -> Set<String> {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return Set((try JSONSerialization.jsonObject(with: encoder.encode(value)) as! [String: Any]).keys)
    }

    /// The meeting view adds no stored field. A `Note` encodes the 1.5.0 keys and no others, so a
    /// rollback to 1.5.0 loses nothing and an older build does not erase a key it does not know.
    func testTheNoteFormatIsTheFrozenOneFiveZeroSet() throws {
        let full = Note(title: "t", body: "b", deletedAt: Date(), isPinned: true, transcript: "x",
                        audio: NoteAudio(fileName: "a.m4a", durationMs: 1), colorIndex: 2)
        XCTAssertEqual(try encodedKeys(full), ["id", "title", "body", "createdAt", "updatedAt", "deletedAt",
                                                "isPinned", "transcript", "audio", "colorIndex"])
        XCTAssertEqual(try encodedKeys(try XCTUnwrap(full.audio)), ["fileName", "durationMs"])
        XCTAssertEqual(try encodedKeys(NotesSyncClient.NoteWire(full)),
                       ["id", "title", "body", "createdAt", "updatedAt", "deletedAt"])
    }

    /// A notes file as 1.5.0 wrote it: a written meeting note with its recording, a placeholder
    /// from before the pass finished, and a note pulled from another Mac. Literal on purpose: it
    /// is what is already on disk, whatever the code writes now.
    @MainActor
    func testAFrozenOneFiveZeroNotesFileDecodesListsAndParses() throws {
        let json = """
            {"notes":[
            {"id":"11111111-1111-1111-1111-111111111111","title":"Weekly sync",
             "body":"## Summary\\nShipped.\\n\\n## Action items\\n- [ ] Priya: send the deck\\n\\nWritten by the on-device model from speech recognition.\\n\\n## My notes\\ncall Priya",
             "createdAt":"2026-12-03T10:00:00Z","updatedAt":"2026-12-03T10:30:00Z","isPinned":false,
             "transcript":"[00:05] You: hello\\n\\n[00:20] Others: hi there",
             "audio":{"fileName":"11111111-1111-1111-1111-111111111111.m4a","durationMs":1800000},"colorIndex":1},
            {"id":"22222222-2222-2222-2222-222222222222","title":"Call","body":"Writing notes...",
             "createdAt":"2026-12-03T11:00:00Z","updatedAt":"2026-12-03T11:00:00Z",
             "transcript":"[00:05] Others: hello"},
            {"id":"33333333-3333-3333-3333-333333333333","title":"Standup",
             "body":"Notes could not be written. The transcript is saved on the Mac that recorded this meeting.",
             "createdAt":"2026-12-03T12:00:00Z","updatedAt":"2026-12-03T12:00:00Z","isPinned":false,"colorIndex":3}
            ],"reminders":[],"dirtyIDs":[]}
            """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("frozen-\(UUID()).json")
        try Data(json.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = NotesStore(fileURL: url, load: true)
        let notes = store.visibleNotes
        XCTAssertEqual(notes.count, 3)
        XCTAssertTrue(notes.allSatisfy(Reader.isMeetingNote))
        let by = Dictionary(uniqueKeysWithValues: notes.map { ($0.title, $0) })
        let written = try XCTUnwrap(by["Weekly sync"])
        XCTAssertEqual(Reader.sections(of: written.body).map(\.heading), ["Summary", "Action items", "My notes"])
        XCTAssertEqual(Reader.turns(of: try XCTUnwrap(written.transcript)).map(\.speaker), [.me, .others])
        XCTAssertEqual(Reader.state(of: written, inFlight: [], modelInstalled: true).kind, .written)
        let placeholder = try XCTUnwrap(by["Call"])
        XCTAssertEqual(Reader.state(of: placeholder, inFlight: [], modelInstalled: true).kind, .interrupted)
        let pulled = try XCTUnwrap(by["Standup"])
        XCTAssertEqual(Reader.state(of: pulled, inFlight: [], modelInstalled: true),
                       Reader.State(kind: .failed, lowConfidence: false, recordedElsewhere: true))
        // A tick on the stored body goes through the one mutator and touches one line.
        let line = written.body.components(separatedBy: "\n").firstIndex(of: "- [ ] Priya: send the deck")!
        store.updateNote(written.id) {
            $0.body = Reader.tick(body: $0.body, line: line, expected: "- [ ] Priya: send the deck")
        }
        XCTAssertTrue(try XCTUnwrap(store.notes.first { $0.id == written.id }).body.contains("- [x] Priya: send the deck"))
    }
}
