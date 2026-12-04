import Foundation

/// Reads a meeting note without changing it. Pure and Foundation-only.
///
/// A meeting note is an ordinary `Note`: a Markdown `body` that the model, the app and the
/// person all write, and a `transcript` of "[mm:ss] You: ..." turns. There is no stored kind
/// (a stored field is a data-format change), so this type reads the two strings.
///
/// **Rules that hold for every function here**
/// - It never hides text. What it cannot parse comes back as plain lines or a plain turn.
/// - A line keeps its index (`body.components(separatedBy: "\n")`). An edit names a line by
///   index plus the text the caller saw, and a mismatch changes nothing.
/// - No function builds a body from parsed sections. An edit changes one line, or the text
///   after the last "## My notes" heading, and returns every other byte as it was.
/// - Everything after the last "## My notes" heading is one verbatim block. A typed
///   "## Questions" or "- [ ]" in it is plain text.
/// - The notice strings of 1.5.0 are frozen (`MeetingNotesGenerator`). A notice matches only
///   as a whole line at the start of the body. The footer matches only as a whole line above
///   "## My notes", or at the end of the body.
enum MeetingNoteReader {
    // MARK: - Body

    struct Line: Equatable {
        /// Index in `body.components(separatedBy: "\n")`.
        let index: Int
        let text: String
        /// The frozen "Written by the on-device model..." line, where `finalBody` puts it.
        let isFooter: Bool
    }

    struct Section: Equatable {
        /// The heading text as written, or nil for the lead block before the first heading.
        let heading: String?
        let headingIndex: Int?
        /// The lines under the heading. For the "My notes" block, every line after it.
        let lines: [Line]
        let isOwnNotes: Bool

        /// Only "## Action items" counts and ticks. The typed block never does.
        var isActionItems: Bool { !isOwnNotes && heading == MeetingNoteReader.actionItemsHeading }
    }

    static let actionItemsHeading = "Action items"

    /// A line that `NoteMarkdown.classify` calls a heading starts a section. Text before the
    /// first heading is the lead block, and a body with no heading is that one block. An
    /// unknown heading is a section like any other and shows as written.
    static func sections(of body: String) -> [Section] {
        let lines = body.components(separatedBy: "\n")
        let own = ownNotesIndex(in: lines)
        let end = own ?? lines.count
        let footer = footerIndex(in: lines, before: end)
        var out: [Section] = []
        var heading: String?
        var headingIndex: Int?
        var current: [Line] = []
        func flush() {
            if heading != nil || !current.isEmpty {
                out.append(Section(heading: heading, headingIndex: headingIndex, lines: current, isOwnNotes: false))
            }
        }
        for index in 0..<end {
            if case .heading(let text) = NoteMarkdown.classify(lines[index]) {
                flush()
                heading = text
                headingIndex = index
                current = []
            } else {
                current.append(Line(index: index, text: lines[index], isFooter: index == footer))
            }
        }
        flush()
        if let own {
            let block = ((own + 1)..<lines.count).map { Line(index: $0, text: lines[$0], isFooter: false) }
            out.append(Section(heading: "My notes", headingIndex: own, lines: block, isOwnNotes: true))
        }
        return out
    }

    /// The index of the last "## My notes" heading, found by the rule `ownNotesBlock(in:)`
    /// uses: a line that is exactly the heading, after a blank line and before another line.
    /// The two must agree, because the second write of the notes pass keeps the block it finds.
    private static func ownNotesIndex(in lines: [String]) -> Int? {
        lines.indices.last { index in
            index >= 1 && index + 1 < lines.count && lines[index - 1].isEmpty
                && lines[index] == MeetingNotesGenerator.ownNotesHeading
        }
    }

    /// The footer line: the last non-blank line before `end`, when it is the frozen text.
    private static func footerIndex(in lines: [String], before end: Int) -> Int? {
        guard let last = lines[..<end].lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              lines[last].trimmingCharacters(in: .whitespaces) == MeetingNotesGenerator.notesFooter
        else { return nil }
        return last
    }

    /// Flip the box of one action item. It changes only when line `line` holds exactly
    /// `expected`, that text is a task, and the line sits inside "## Action items". Any other
    /// case returns `body` unchanged, and the view parses again.
    static func tick(body: String, line: Int, expected: String) -> String {
        guard sections(of: body).contains(where: { $0.isActionItems && $0.lines.contains { $0.index == line } }),
              case .task(let done, _) = NoteMarkdown.classify(expected)
        else { return body }
        var lines = body.components(separatedBy: "\n")
        guard lines.indices.contains(line), lines[line] == expected,
              let open = lines[line].firstIndex(of: "[")
        else { return body }
        let box = lines[line].index(after: open)
        lines[line].replaceSubrange(box...box, with: done ? " " : "x")
        return lines.joined(separator: "\n")
    }

    /// Replace the text after the last "## My notes" heading, and nothing else. A body with no
    /// such heading gets one at the end, unless `text` is empty.
    static func replacingOwnNotes(body: String, with text: String) -> String {
        let lines = body.components(separatedBy: "\n")
        guard let own = ownNotesIndex(in: lines) else {
            return text.isEmpty ? body : body + "\n\n" + MeetingNotesGenerator.ownNotesHeading + "\n" + text
        }
        return lines[...own].joined(separator: "\n") + "\n" + text
    }

    // MARK: - Transcript

    struct Turn: Equatable {
        /// Paragraph order in the transcript.
        let index: Int
        /// Nil for a plain turn: a paragraph with no "[mm:ss] You:" header.
        let speaker: MeetingSpeaker?
        /// Seconds from the start of the meeting to when the words landed (not when said).
        let seconds: Int?
        /// The words after the header, or the whole paragraph for a plain turn.
        let text: String
    }

    /// One turn per paragraph. A paragraph that starts "[mm:ss]" or "[h:mm:ss]" and then "You:"
    /// or "Others:" is a spoken turn (what `MeetingTranscript.rendered()` writes). Any other
    /// paragraph is a plain turn that holds its text as it is.
    static func turns(of transcript: String) -> [Turn] {
        transcript.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .enumerated()
            .map { index, paragraph in
                if let header = header(of: paragraph) {
                    return Turn(index: index, speaker: header.speaker, seconds: header.seconds, text: header.text)
                }
                return Turn(index: index, speaker: nil, seconds: nil, text: paragraph)
            }
    }

    /// A turn longer than this many words is split for display. A transcript whose live feed
    /// failed is one turn of the whole meeting, and one `Text` of 50,000 characters hangs the view.
    static let rowWords = 120
    /// With no sentence end, a row is cut here so a run of unpunctuated speech still ends.
    private static let rowWordsHardCap = 180

    /// The turn's text as rows of about `rowWords` words, cut at a sentence end. Every word is
    /// in exactly one row, and the text between two words is kept as it was.
    static func displayRows(of turn: Turn) -> [String] {
        let text = turn.text
        var words: [Range<String.Index>] = []
        var start: String.Index?
        for index in text.indices {
            if text[index].isWhitespace {
                if let from = start { words.append(from..<index); start = nil }
            } else if start == nil {
                start = index
            }
        }
        if let from = start { words.append(from..<text.endIndex) }
        guard words.count > rowWords else { return [text] }
        var rows: [String] = []
        var first = 0
        for (offset, range) in words.enumerated() {
            let count = offset - first + 1
            let endsSentence = text[range].last.map { ".!?…".contains($0) } ?? false
            if (count >= rowWords && endsSentence) || count >= rowWordsHardCap || offset == words.count - 1 {
                rows.append(String(text[words[first].lowerBound..<range.upperBound]))
                first = offset + 1
            }
        }
        return rows
    }

    /// A spoken turn's words land 11 to 25 s after they are said, so a click on a time seeks
    /// this many seconds earlier. shortcut: 15 is read from the capture notes, not measured.
    /// The real-call check "play 10 lines" sets it.
    static let seekLead: TimeInterval = 15

    /// Whether a click on a time in the transcript seeks. **Off until the real call passes the seek
    /// bar** ("play 10 lines": the click lands on the words, with `seekLead` as it is). `seekTime`
    /// and the stop-time rule are built and tested, and the view shows the time as plain text
    /// until this is true.
    static let timeClickSeeks = false

    /// A stamp this close to the recording's end is the stop time, not a landing time. A turn of
    /// more than `rowWords` words gets a wider margin: it is what a feed that never confirmed a
    /// window files at the stop.
    private static let stopStampSlack: TimeInterval = 2
    private static let longTurnStopStampSlack: TimeInterval = 5

    /// Where the player should start for `turn`, or nil. A plain turn has no time. A turn stamped
    /// at the stop time (the final text of a feed that never confirmed a window) offers no seek,
    /// because it holds the whole meeting and would send the player to the end.
    static func seekTime(for turn: Turn, duration: TimeInterval) -> TimeInterval? {
        guard let seconds = turn.seconds else { return nil }
        let isLong = turn.text.split(whereSeparator: \.isWhitespace).count > rowWords
        guard TimeInterval(seconds) < duration - (isLong ? longTurnStopStampSlack : stopStampSlack) else { return nil }
        return max(0, TimeInterval(seconds) - seekLead)
    }

    private static func header(of paragraph: String) -> (speaker: MeetingSpeaker, seconds: Int, text: String)? {
        guard paragraph.hasPrefix("["), let close = paragraph.firstIndex(of: "]") else { return nil }
        let parts = paragraph[paragraph.index(after: paragraph.startIndex)..<close]
            .split(separator: ":", omittingEmptySubsequences: false)
        // The two shapes `MeetingTranscript.timestamp` writes: "mm:ss" and "h:mm:ss".
        let widths = parts.map(\.count)
        guard widths == [2, 2] || (widths.count == 3 && widths[0] >= 1 && widths[1...] == [2, 2]),
              parts.allSatisfy({ $0.allSatisfy { ("0"..."9").contains($0) } })
        else { return nil }
        let seconds = parts.reduce(0) { $0 * 60 + (Int($1) ?? 0) }
        let rest = paragraph[paragraph.index(after: close)...].drop { $0 == " " }
        for speaker in [MeetingSpeaker.me, .others] where rest.hasPrefix(speaker.label + ":") {
            let text = rest.dropFirst(speaker.label.count + 1).trimmingCharacters(in: .whitespacesAndNewlines)
            return (speaker, seconds, text)
        }
        return nil
    }

    private static func startsWithTurnHeader(_ transcript: String) -> Bool {
        header(of: String(transcript.drop { $0.isWhitespace })) != nil
    }

    // MARK: - State

    enum Kind: Equatable {
        /// The notes pass is running here, or the body says it is and this Mac cannot tell.
        case writing
        /// The body says "Writing notes..." and nothing is running: the app quit mid-pass.
        case interrupted
        case written
        case noModel
        case tooShort
        case nothingClear
        case failed
        case noSpeech
    }

    struct State: Equatable {
        let kind: Kind
        /// The body opens with the low-confidence warning.
        let lowConfidence: Bool
        /// No transcript and no recording on this Mac: the meeting was recorded on another Mac.
        let recordedElsewhere: Bool
    }

    /// What the note says about its own summary.
    ///
    /// `inFlight` is the ids of notes whose notes pass is running, and one in flight is `.writing`
    /// whatever its body says. `.interrupted` needs a placeholder body, no pass running and a
    /// transcript to write from. A placeholder with no transcript is a note from another Mac: it
    /// stays `.writing` (or `.noModel`) with `recordedElsewhere` set, and never offers a write.
    /// `modelInstalled` only decides whether a note that can be written reads `.interrupted` (write
    /// it) or `.noModel` (install the model first).
    static func state(of note: Note, inFlight: Set<UUID>, modelInstalled: Bool) -> State {
        let head = head(of: note.body.components(separatedBy: "\n"))
        let elsewhere = note.transcript == nil && note.audio == nil
        func state(_ kind: Kind) -> State {
            State(kind: kind, lowConfidence: head.lowConfidence, recordedElsewhere: elsewhere)
        }
        if inFlight.contains(note.id) { return state(.writing) }
        switch head.notice {
        case .writing?, .noModel?:
            guard note.transcript != nil else { return state(head.notice == .writing ? .writing : .noModel) }
            return state(modelInstalled ? .interrupted : .noModel)
        case let kind?: return state(kind)
        case nil: return state(.written)
        }
    }

    /// The frozen notice table: every 1.5.0 line that opens a body, mapped to its state. New
    /// wording gets a new constant and a new row, and the old row stays.
    private static let notices: [String: Kind] = {
        let generator = MeetingNotesGenerator.self
        var table: [String: Kind] = [
            generator.writingNotice: .writing,
            generator.noModelNotice: .noModel,
            generator.noSpeechNotice: .noSpeech,
        ]
        for hasAudio in [true, false] {
            let saved = generator.savedNotice(hasAudio: hasAudio)
            table["\(generator.shortTranscriptNotice) \(saved)"] = .tooShort
            table["\(generator.notesFailedNotice) \(saved)"] = .failed
            table["\(generator.nothingClearNotice) \(saved)"] = .nothingClear
        }
        return table
    }()

    /// The start of a body: the low-confidence warning line, then a notice line. Blank lines
    /// between are skipped, and only a whole line matches.
    private static func head(of lines: [String]) -> (lowConfidence: Bool, notice: Kind?) {
        var index = lines.startIndex
        func skipBlank() {
            while index < lines.endIndex, lines[index].trimmingCharacters(in: .whitespaces).isEmpty { index += 1 }
        }
        skipBlank()
        let low = index < lines.endIndex
            && lines[index].trimmingCharacters(in: .whitespaces) == MeetingNotesGenerator.lowConfidenceNotice
        if low { index += 1; skipBlank() }
        let notice = index < lines.endIndex ? notices[lines[index].trimmingCharacters(in: .whitespaces)] : nil
        return (low, notice)
    }

    // MARK: - Is it a meeting note

    /// Three signals, because a note has no stored kind: the `.m4a` recording that
    /// `MeetingAudioRecorder.finish` writes (a dictated note's is `.wav`), a transcript that
    /// starts with a turn header, or a frozen notice or footer line in the body. The first
    /// two hold only on the Mac that recorded the meeting. The third is in the synced body, so
    /// a note from another Mac still reads as a meeting note.
    // shortcut: a meeting whose recording failed to mix, with no transcript, is found only by
    // its body. A person who deletes every frozen line from the body of a synced note turns it
    // into a plain note. Upgrade when `Note` may carry a stored kind (a data-format decision).
    static func isMeetingNote(_ note: Note) -> Bool {
        if note.audio?.fileName.hasSuffix(".m4a") == true { return true }
        if let transcript = note.transcript, startsWithTurnHeader(transcript) { return true }
        let lines = note.body.components(separatedBy: "\n")
        let head = head(of: lines)
        if head.lowConfidence || head.notice != nil { return true }
        return footerIndex(in: lines, before: ownNotesIndex(in: lines) ?? lines.count) != nil
    }

    /// The meeting note a request for `id` opens, or nil (open the list): the note must be stored,
    /// not deleted, and read as a meeting note.
    static func openableMeeting(id: UUID, in notes: [Note]) -> Note? {
        notes.first { $0.id == id && $0.deletedAt == nil && isMeetingNote($0) }
    }

    // MARK: - Copy

    /// The note as text to paste: no heading marks, no task brackets, no "- None" line and no
    /// footer. A section left with nothing loses its heading. The "My notes" block follows
    /// under its name with its lines as typed (a run of blank lines still shrinks to one).
    /// "Copy all as Markdown" does not use this: it copies `body`.
    static func copyText(of body: String) -> String {
        var out: [String] = []
        for section in sections(of: body) {
            var lines: [String] = []
            for line in section.lines where !line.isFooter {
                if section.isOwnNotes { lines.append(line.text); continue }
                switch NoteMarkdown.classify(line.text) {
                case .bullet("None"): continue
                case .task(_, let text): if !text.isEmpty { lines.append("- " + text) }
                default: lines.append(line.text)
                }
            }
            guard lines.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { continue }
            if let heading = section.heading { out.append(heading) }
            out.append(contentsOf: lines)
        }
        var collapsed: [String] = []
        for line in out where !(line.trimmingCharacters(in: .whitespaces).isEmpty && collapsed.last?.isEmpty != false) {
            collapsed.append(line.trimmingCharacters(in: .whitespaces).isEmpty ? "" : line)
        }
        return collapsed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Progress

    /// "part 2 of 5". `MeetingNotesGenerator.finalNotes` reports a 0-based index and one more
    /// than the chunk count as the total (the last part is the call that writes the notes).
    /// The label never reads "part 0" and never passes the total.
    static func progressLabel(index: Int, total: Int) -> String {
        let total = max(total, 1)
        return "part \(min(max(index, 0) + 1, total)) of \(total)"
    }
}
