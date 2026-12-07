import Foundation

/// Applies the user's glossary to a finished transcript by plain text
/// replacement — the safe alternative to FluidAudio's streaming CTC rescorer,
/// which corrupts (empties/truncates) transcripts in streaming mode.
///
/// For each glossary entry, every whole-word occurrence of the canonical term
/// *or any of its aliases* (case-insensitive) is rewritten to the canonical
/// form. This fixes casing ("nvidia" → "NVIDIA") and known mishearings
/// ("laser" → "Lazur", fed by the manual aliases and the auto-learn feature).
/// Deterministic and non-destructive: it can only substitute words, never drop
/// them.
enum VocabularyPostProcessor {
    /// Terms shorter than this are ignored to avoid rewriting incidental short
    /// words; mirrors FluidAudio's own `minTermLength` guard.
    private static let minLength = 2

    static func apply(_ text: String, glossary lines: [String]) -> String {
        applyCounting(text, glossary: lines).text
    }

    /// Like `apply`, but also reports how many whole-word substitutions actually
    /// changed the text — the "dictionary fixes" figure on the usage dashboard.
    /// Only replacements whose matched text differs from the canonical form
    /// count (a form already in canonical shape is a no-op, not a fix).
    static func applyCounting(_ text: String, glossary lines: [String]) -> (text: String, substitutions: Int) {
        guard !text.isEmpty else { return (text, 0) }
        return Compiled(lines).applyCounting(text)
    }

    /// The glossary with its patterns built once. A meeting fixes every line it
    /// makes, and building the patterns per line held the main actor for seconds
    /// at Stop on a long call. Equal when the lines are equal.
    struct Compiled: Equatable, @unchecked Sendable {
        let lines: [String]
        private let rules: [(regex: NSRegularExpression, replacement: String)]

        init(_ lines: [String]) {
            self.lines = lines
            var rules: [(regex: NSRegularExpression, replacement: String)] = []
            for term in lines.compactMap({ VocabularyTermParser.parse($0) }) {
                let canonical = term.text
                // Longer forms first so a multi-word alias wins over its own words.
                let forms = ([canonical] + term.aliases)
                    .filter { $0.count >= minLength }
                    .sorted { $0.count > $1.count }
                // Skip a form that already equals the canonical exactly — nothing
                // to change — but still run when only the casing differs. The
                // canonical itself runs last, to normalize its casing ("Nvidia" → "NVIDIA").
                for form in forms where form != canonical {
                    if let regex = wholeWordRegex(form) { rules.append((regex, canonical)) }
                }
                if let regex = wholeWordRegex(canonical) { rules.append((regex, canonical)) }
            }
            self.rules = rules
        }

        var isEmpty: Bool { rules.isEmpty }

        func apply(_ text: String) -> String { applyCounting(text).text }

        func applyCounting(_ text: String) -> (text: String, substitutions: Int) {
            var result = text
            var substitutions = 0
            for rule in rules {
                let (next, n) = replace(in: result, rule.regex, with: rule.replacement)
                result = next
                substitutions += n
            }
            return (result, substitutions)
        }

        static func == (lhs: Compiled, rhs: Compiled) -> Bool { lhs.lines == rhs.lines }
    }

    /// Case-insensitive whole-word pattern for `form`. Word boundaries keep "rag"
    /// from touching "ragged" or "storage".
    private static func wholeWordRegex(_ form: String) -> NSRegularExpression? {
        let escaped = NSRegularExpression.escapedPattern(for: form)
        // Custom boundaries: a form may start/end with non-word chars, so anchor
        // on "not a letter/digit" rather than \b (which fails around such forms).
        let pattern = "(?<![\\p{L}\\p{N}])\(escaped)(?![\\p{L}\\p{N}])"
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    /// Replacement that preserves surrounding punctuation and spacing.
    private static func replace(in text: String, _ regex: NSRegularExpression, with replacement: String) -> (text: String, count: Int) {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        // Count only matches whose text actually differs from the replacement, so
        // an already-canonical occurrence isn't tallied as a correction.
        let matches = regex.matches(in: text, options: [], range: fullRange)
        var changed = 0
        for match in matches {
            if let r = Range(match.range, in: text), String(text[r]) != replacement { changed += 1 }
        }
        let escapedReplacement = NSRegularExpression.escapedTemplate(for: replacement)
        let result = regex.stringByReplacingMatches(in: text, options: [], range: fullRange, withTemplate: escapedReplacement)
        return (result, changed)
    }
}
