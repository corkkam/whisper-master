import Foundation

/// Who said a line. Known by which stream it came from, not by voice: the mic is
/// you, the call app's audio is everyone else.
enum MeetingSpeaker: String, Codable, Sendable {
    case me
    case others

    var label: String {
        switch self {
        case .me: return "You"
        case .others: return "Others"
        }
    }
}

struct MeetingSegment: Equatable, Sendable, Identifiable {
    let id = UUID()
    var speaker: MeetingSpeaker
    /// Milliseconds from the start of the meeting to when the words landed. The
    /// streaming engine confirms in ~11 s windows, so this is coarse by design.
    var atMs: Int
    var text: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.speaker == rhs.speaker && lhs.atMs == rhs.atMs && lhs.text == rhs.text
    }
}

/// The two-track meeting transcript. Pure, so the merge rules are tested
/// without audio.
struct MeetingTranscript: Equatable, Sendable {
    private(set) var segments: [MeetingSegment] = []
    /// Each track's cumulative text as last taken, as normalized words: all of it
    /// is already in `segments`. The engine re-sends the whole confirmed text on
    /// every update, and the next one is aligned against this.
    private var takenWords: [MeetingSpeaker: [String]] = [:]
    /// The user's "Words to get right" lines, applied to each line as it is made, with
    /// the same whole-word replacement dictation uses. The live view, the saved
    /// transcript and the notes model then all read the right names. The alignment
    /// reads `takenWords`, which stay raw, so this cannot move a seam.
    var glossary: [String] = [] {
        didSet { compiledGlossary = VocabularyPostProcessor.Compiled(glossary) }
    }
    private var compiledGlossary = VocabularyPostProcessor.Compiled([])

    /// How many of the last taken words are matched to find the seam when the new
    /// text is not a straight continuation, and the fewest that still count.
    static let seamAnchorWords = 8
    static let seamMinimumWords = 3

    /// A mic line this close in time to a matching call line is the speakers
    /// leaking into the mic, not you repeating them. Wide, because both tracks
    /// confirm on their own ~11 s windows.
    static let echoWindowMs = 15_000
    /// Share of a mic line's words that must also be in the nearby call line.
    static let echoOverlap = 0.6

    /// At stop, the final text may hold this many more words than the live text had
    /// before the seam. Fewer is an edit here and there. This many or more is a
    /// stretch the live text never had (a window it missed).
    static let missedWordsMinimum = 10

    /// Take one track's cumulative text and keep only what is new.
    mutating func ingest(confirmed: String, from speaker: MeetingSpeaker, atMs: Int) {
        let (words, normalized) = Self.tokens(confirmed)
        guard !words.isEmpty else { return }
        let taken = takenWords[speaker] ?? []
        // A late, shorter copy of what is already taken. Taking it would roll the
        // taken words back, and the next update would add the difference twice.
        if normalized.count <= taken.count, taken.starts(with: normalized) { return }
        let start = Self.seam(in: normalized, after: taken)
        takenWords[speaker] = normalized
        guard start < words.count else { return }
        let fresh = words[start...].joined(separator: " ")
        segments.append(MeetingSegment(speaker: speaker, atMs: atMs, text: applyingGlossary(fresh)))
    }

    /// shortcut: a line is fixed on its own, so a two-word alias split across two
    /// lines is missed. Fix whole turns in `rendered()` if that shows up in notes.
    private func applyingGlossary(_ text: String) -> String {
        compiledGlossary.isEmpty ? text : compiledGlossary.apply(text)
    }

    /// Take one track's final text at stop. The engine builds it from every window,
    /// so it is the whole truth. Usually it is the live text plus a tail, and that is
    /// `ingest(confirmed:)`. When it holds a stretch the live text never had, the
    /// seam would skip that stretch. Then the track's own segments are re-cut from the
    /// final text: each keeps its time and takes its share of the words, so no word
    /// is lost or repeated.
    ///
    /// shortcut: the share is by word count, so a cut can sit a few words from where
    /// the speaker paused. Only the time of a line is at stake, never a word.
    mutating func ingest(final: String, from speaker: MeetingSpeaker, atMs: Int) {
        let (words, normalized) = Self.tokens(final)
        let taken = takenWords[speaker] ?? []
        guard !words.isEmpty, !taken.isEmpty,
              Self.seam(in: normalized, after: taken) - taken.count >= Self.missedWordsMinimum
        else {
            ingest(confirmed: final, from: speaker, atMs: atMs)
            return
        }
        takenWords[speaker] = normalized
        // One glossary pass over the whole text, so a long call is not fixed line by line.
        let fixed = applyingGlossary(words.joined(separator: " ")).split(whereSeparator: \.isWhitespace)
        let mine = segments.indices.filter { segments[$0].speaker == speaker }
        let counts = mine.map { segments[$0].text.split(whereSeparator: \.isWhitespace).count }
        let total = max(1, counts.reduce(0, +))
        var done = 0
        var from = 0
        for (index, count) in zip(mine, counts) {
            done += count
            let to = Int((Double(done) / Double(total) * Double(fixed.count)).rounded())
            segments[index].text = fixed[from..<to].joined(separator: " ")
            from = to
        }
        segments.removeAll { $0.text.isEmpty }
    }

    /// Where the words not yet in the transcript begin in `words`, given the
    /// cumulative text already taken.
    ///
    /// While streaming, each update is the last one with words added, so `taken`
    /// is a prefix and the answer is its length. The final text is not like that:
    /// `stop()` rebuilds it from tokens rather than from the confirmed track, so
    /// over an hour a word here and there differs, and slicing it by count either
    /// repeats the tail or drops it. When `taken` is not a prefix, the seam is
    /// where the last few taken words reappear, picking the match nearest to where
    /// it would be if nothing had changed. With no match, the count is all there is.
    static func seam(in words: [String], after taken: [String]) -> Int {
        guard !taken.isEmpty else { return 0 }
        if words.count >= taken.count, words.starts(with: taken) { return taken.count }
        for length in stride(from: min(seamAnchorWords, taken.count), through: seamMinimumWords, by: -1) {
            let anchor = taken.suffix(length)
            var best: Int?
            for end in stride(from: length, through: words.count, by: 1)
            where words[(end - length)..<end].elementsEqual(anchor) {
                if best.map({ abs(end - taken.count) < abs($0 - taken.count) }) ?? true { best = end }
            }
            if let best { return best }
        }
        return min(taken.count, words.count)
    }

    /// The words of a text and their normalized forms, side by side. A word that
    /// normalizes to nothing (the lone "." a silent window can decode) is dropped
    /// from both, so the two arrays stay aligned and the seam is not shifted by it.
    private static func tokens(_ text: String) -> (words: [Substring], normalized: [String]) {
        var words: [Substring] = []
        var normalized: [String] = []
        for word in text.split(whereSeparator: \.isWhitespace) {
            let key = Self.normalized(word)
            guard !key.isEmpty else { continue }
            words.append(word)
            normalized.append(key)
        }
        return (words, normalized)
    }

    /// Case and punctuation do not make a word new: the final pass can capitalize
    /// or punctuate differently from the streaming one.
    private static func normalized(_ word: Substring) -> String {
        String(word.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" })
    }

    /// The transcript with echo removed: a mic line dropped when a call line
    /// within `echoWindowMs` carries most of its words.
    var cleanedSegments: [MeetingSegment] {
        let others = segments.filter { $0.speaker == .others }
        return segments.filter { segment in
            guard segment.speaker == .me else { return true }
            let mine = Self.wordSet(segment.text)
            guard mine.count >= 3 else { return true }
            return !others.contains { other in
                abs(other.atMs - segment.atMs) <= Self.echoWindowMs
                    && Double(mine.intersection(Self.wordSet(other.text)).count) / Double(mine.count)
                        >= Self.echoOverlap
            }
        }
    }

    var isEmpty: Bool { segments.isEmpty }

    var wordCount: Int {
        cleanedSegments.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
    }

    /// Plain text, one paragraph per speaker turn: "[03:12] You: …". This is what
    /// is stored as the note's local transcript and what the notes model reads.
    func rendered() -> String {
        var lines: [String] = []
        var current: (speaker: MeetingSpeaker, atMs: Int, text: String)?
        for segment in cleanedSegments {
            if let open = current, open.speaker == segment.speaker {
                current = (open.speaker, open.atMs, open.text + " " + segment.text)
            } else {
                if let open = current { lines.append(Self.line(open)) }
                current = (segment.speaker, segment.atMs, segment.text)
            }
        }
        if let open = current { lines.append(Self.line(open)) }
        return lines.joined(separator: "\n\n")
    }

    /// Text confirmed after `atMs`, for the rolling live notes.
    func rendered(after atMs: Int) -> String {
        var copy = self
        copy.segments = cleanedSegments.filter { $0.atMs > atMs }
        return copy.rendered()
    }

    static func timestamp(_ ms: Int) -> String {
        let seconds = ms / 1000
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private static func line(_ turn: (speaker: MeetingSpeaker, atMs: Int, text: String)) -> String {
        "[\(timestamp(turn.atMs))] \(turn.speaker.label): \(turn.text)"
    }

    private static func wordSet(_ text: String) -> Set<String> {
        Set(text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init))
    }
}
