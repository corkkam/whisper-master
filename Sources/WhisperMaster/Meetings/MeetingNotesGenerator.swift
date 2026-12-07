import Foundation

/// Turns a meeting transcript into notes with the on-device general model.
///
/// The model call is injected (`Generate`) so tests run without a model. Live
/// code passes `MlxCleanupService.general.generateAgent`, which has a 4k-ish
/// useful context, so a long meeting is **map-reduced**: each chunk becomes
/// bullets, then the bullets become notes. A chunk whose call fails is skipped,
/// not fatal — notes from most of a meeting beat no notes.
///
/// **Each call's ceiling is the model's, not this type's.** 12 s on a
/// non-reasoning model (the shipped Instruct assistant); on a reasoning assistant
/// (the Thinking model, when it is the only one on disk), up to
/// `MlxCleanupService.reasoningTimeoutSeconds` (60 s) per call, so a one-hour
/// meeting (~13 calls) can take minutes to write up. That cost has not been
/// measured on a real meeting yet.
struct MeetingNotesGenerator {
    typealias Generate = @Sendable (_ user: String, _ system: String, _ maxTokens: Int) async -> String?

    let generate: Generate

    /// Words per map chunk. Big enough that a 1 h meeting is ~12 calls, small
    /// enough that one chunk plus its answer fits well inside a call's budget.
    static let chunkWords = 700

    /// Fewest spoken words that justify a written summary. Below it, a small model
    /// invents content to fill the sections. See `hasEnoughSpeech`.
    static let minimumWords = 30

    /// Mean recognition confidence under which the notes carry a warning.
    /// shortcut: one cut from two samples (clean speech 0.94 to 0.99, the owner's
    /// 2026-12-03 Slack test 0.73). Calibrate it on more real meetings.
    static let lowConfidence: Float = 0.78

    // These strings go into `Note.body`, which syncs, while the transcript and the recording
    // do not. So each one must stay true on a Mac that did not record the meeting.
    //
    // **Every string from here to `notesFooter`, and `savedNotice`, is frozen as of 1.5.0.**
    // Notes already stored and synced hold them, and `MeetingNoteReader` finds a meeting note
    // and its state by matching them as whole lines. A reworded string would turn every old
    // note into plain text. New wording gets a new constant, and the reader's table learns
    // both. `MeetingNoteReaderTests.testTheFrozenStringsAreLiteral` locks each one.
    static let lowConfidenceNotice =
        "The speech was hard to recognise. Check the transcript on the Mac that recorded this meeting before you rely on these notes."

    static let shortTranscriptNotice = "Too little speech was recognised to write notes."

    static let notesFailedNotice = "Notes could not be written."

    /// The model answered, and no part of the meeting held anything worth noting.
    static let nothingClearNotice = "Nothing in the speech was clear enough to note."

    static let notesFooter = "Written by the on-device model from speech recognition."

    /// The three bodies `MeetingController.placeholderBody` files before the notes pass.
    static let noSpeechNotice = "No speech was transcribed. The recording is saved."
    static let writingNotice = "Writing notes..."
    static let noModelNotice =
        "Transcript and recording saved. Install the assistant model in Settings to get meeting notes."

    /// The heading `appendingOwnNotes` writes. `finalBody` keeps the footer above it.
    static let ownNotesHeading = "## My notes"

    static let chunkSystem = """
        You take meeting notes. You get part of a meeting transcript from speech recognition. \
        Lines start with a timestamp and a speaker ("You" is the note taker, "Others" is \
        everyone else on the call). The text may hold recognition errors. \
        Write only what the transcript says. Skip words that make no sense. \
        Write 1 to 5 short bullet points with the facts, decisions, numbers, names and tasks \
        in this part. Write 1 or 2 when the part is short. Name a person only when the \
        transcript names that person. Use "- " for each bullet. \
        If the part holds nothing worth noting, answer "-". No preamble.
        """

    static let reduceSystem = """
        You write the final notes for a meeting from bullet points taken during it. \
        The bullets come from speech recognition and may hold errors. \
        Answer in Markdown with exactly these sections, in this order:
        ## Summary
        (1 to 3 sentences)
        ## Decisions
        (bullets, or "- None")
        ## Action items
        (bullets as "- [ ] task", or "- None")
        ## Key points
        (bullets)
        Rules:
        - Write "- None" under Decisions unless a bullet states a decision.
        - Write "- None" under Action items unless a bullet states a task that someone must do.
        - Never invent an owner. Write "- [ ] Name: task" only when a bullet gives that name.
        - Write only what the bullets say. Do not invent names, dates or numbers.
        - Skip a bullet that makes no sense.
        No preamble.
        """

    static let liveSystem = """
        You take live meeting notes. You get the last few minutes of a meeting transcript. \
        Write 1 to 4 short bullet points with what was said that matters: facts, decisions, tasks. \
        Use "- " for each bullet. Write only what the transcript says. Skip words that make no sense. \
        If nothing matters, answer "-". No preamble.
        """

    /// True when the transcript holds enough speech for a summary.
    static func hasEnoughSpeech(_ transcript: String) -> Bool {
        speechWordCount(transcript) >= minimumWords
    }

    /// Words of speech in a rendered transcript. A "[mm:ss]" timestamp and a
    /// "You:" or "Others:" label at the start of a turn do not count.
    static func speechWordCount(_ transcript: String) -> Int {
        transcript
            .replacingOccurrences(of: #"(?m)^\[[0-9:]+\]\s*(?:You|Others):"#, with: "",
                                  options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).count
    }

    /// The warning for a low mean confidence, or nil. A nil confidence gives no warning.
    static func lowConfidenceWarning(meanConfidence: Float?) -> String? {
        guard let meanConfidence, meanConfidence < lowConfidence else { return nil }
        return lowConfidenceNotice
    }

    /// What is saved: the transcript always, the recording only when it was mixed.
    static func savedNotice(hasAudio: Bool) -> String {
        "The transcript\(hasAudio ? " and recording are" : " is") saved on the Mac that recorded this meeting."
    }

    /// The note body when the transcript is too short for notes.
    static func shortTranscriptBody(ownNotes: String, hasAudio: Bool) -> String {
        appendingOwnNotes("\(shortTranscriptNotice) \(savedNotice(hasAudio: hasAudio))", ownNotes)
    }

    /// The note body when the model failed to write notes. The confidence warning
    /// stays, because it often explains why.
    static func notesFailedBody(ownNotes: String, warning: String?, hasAudio: Bool) -> String {
        unwrittenBody(notesFailedNotice, ownNotes: ownNotes, warning: warning, hasAudio: hasAudio)
    }

    /// The note body when the model answered but found nothing to note.
    static func nothingClearBody(ownNotes: String, warning: String?, hasAudio: Bool) -> String {
        unwrittenBody(nothingClearNotice, ownNotes: ownNotes, warning: warning, hasAudio: hasAudio)
    }

    private static func unwrittenBody(_ notice: String, ownNotes: String, warning: String?,
                                      hasAudio: Bool) -> String {
        let text = [warning, "\(notice) \(savedNotice(hasAudio: hasAudio))"]
            .compactMap { $0 }.joined(separator: "\n\n")
        return appendingOwnNotes(text, ownNotes)
    }

    /// The warning (if any), the model notes, then the footer. `notes` is what
    /// `finalNotes` returns. The footer goes above "## My notes", so it never reads
    /// as the user's own text.
    static func finalBody(notes: String, warning: String?) -> String {
        var model = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        var own = ""
        if let split = model.range(of: "\n\n" + ownNotesHeading + "\n", options: .backwards) {
            own = String(model[split.lowerBound...])
            model = String(model[..<split.lowerBound])
        }
        return [warning, model, notesFooter].compactMap { $0 }.joined(separator: "\n\n") + own
    }

    /// What the user has typed under "## My notes" in a note body: the text after the
    /// last "\n\n## My notes\n", the same split `finalBody` uses. Empty when there is
    /// none. The notes pass reads it from the stored note when it writes, so what the
    /// user typed while the model ran is kept.
    static func ownNotesBlock(in body: String) -> String {
        guard let split = body.range(of: "\n\n" + ownNotesHeading + "\n", options: .backwards) else { return "" }
        return String(body[split.upperBound...])
    }

    /// The body the notes pass writes over the placeholder. `finalNotes` is called with
    /// no own notes; the block comes from `currentBody`, the note as stored at write time.
    static func passBody(_ outcome: Outcome, currentBody: String, warning: String?, hasAudio: Bool) -> String {
        let own = ownNotesBlock(in: currentBody)
        switch outcome {
        case .notes(let notes):
            return appendingOwnNotes(finalBody(notes: notes, warning: warning), own)
        case .nothingClear:
            return nothingClearBody(ownNotes: own, warning: warning, hasAudio: hasAudio)
        case .failed:
            return notesFailedBody(ownNotes: own, warning: warning, hasAudio: hasAudio)
        }
    }

    /// Split a rendered transcript into map chunks on turn boundaries.
    static func chunks(_ transcript: String, maxWords: Int = chunkWords) -> [String] {
        let turns = transcript.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        var chunks: [String] = []
        var current: [String] = []
        var count = 0
        for turn in turns {
            let words = turn.split(whereSeparator: \.isWhitespace).count
            if count + words > maxWords, !current.isEmpty {
                chunks.append(current.joined(separator: "\n\n"))
                current = []
                count = 0
            }
            if words > maxWords {
                // One very long turn: cut it by words so no chunk overruns.
                let all = turn.split(whereSeparator: \.isWhitespace)
                for start in stride(from: 0, to: all.count, by: maxWords) {
                    chunks.append(all[start..<min(start + maxWords, all.count)].joined(separator: " "))
                }
                continue
            }
            current.append(turn)
            count += words
        }
        if !current.isEmpty { chunks.append(current.joined(separator: "\n\n")) }
        return chunks
    }

    /// Bullets for the last few minutes, or nil when nothing worth noting.
    func liveBullets(for recent: String) async -> String? {
        guard !recent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let raw = await generate(recent, Self.liveSystem, 200)
        else { return nil }
        let bullets = Self.bullets(in: raw)
        return bullets.isEmpty ? nil : bullets.joined(separator: "\n")
    }

    enum Outcome: Equatable {
        case notes(String)
        /// At least one call answered, and no answer held a bullet.
        case nothingClear
        /// No call answered, or a quit cut the pass short.
        case failed
    }

    /// Final Markdown notes. `ownNotes` is what the user typed during the
    /// meeting; it is kept verbatim at the end, never rewritten by the model.
    func finalNotes(transcript: String, ownNotes: String,
                    progress: @Sendable (Int, Int) -> Void = { _, _ in }) async -> Outcome {
        let parts = Self.chunks(transcript)
        guard !parts.isEmpty else { return .failed }
        var bullets: [String] = []
        var answered = false
        for (index, part) in parts.enumerated() {
            progress(index, parts.count + 1)
            if let raw = await generate(part, Self.chunkSystem, 320) {
                answered = true
                bullets.append(contentsOf: Self.bullets(in: raw))
            }
        }
        progress(parts.count, parts.count + 1)
        guard !bullets.isEmpty else {
            return answered && !MlxWorkGate.shared.isQuitting ? .nothingClear : .failed
        }
        // Keep the reduce input inside one call's budget.
        let joined = bullets.prefix(80).joined(separator: "\n")
        let notes = await generate(joined, Self.reduceSystem, 700) ?? Self.fallbackNotes(bullets)
        // A quit refuses every chunk after it began, so these notes cover only part of
        // the meeting. Keep the placeholder (it says the transcript is saved) instead.
        guard !MlxWorkGate.shared.isQuitting else { return .failed }
        return .notes(Self.appendingOwnNotes(notes, ownNotes))
    }

    static func appendingOwnNotes(_ notes: String, _ ownNotes: String) -> String {
        let own = ownNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !own.isEmpty else { return notes }
        return notes.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n## My notes\n" + own
    }

    /// When the reduce call fails, the map bullets are still useful on their own.
    static func fallbackNotes(_ bullets: [String]) -> String {
        "## Key points\n" + bullets.joined(separator: "\n")
    }

    /// Lines that are bullets, normalised to "- ". Drops a lone "-".
    static func bullets(in raw: String) -> [String] {
        raw.split(whereSeparator: \.isNewline).compactMap { line in
            var text = line.trimmingCharacters(in: .whitespaces)
            for marker in ["- ", "* ", "• "] where text.hasPrefix(marker) {
                text = String(text.dropFirst(marker.count))
                return text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : "- " + text
            }
            return nil
        }
    }
}
