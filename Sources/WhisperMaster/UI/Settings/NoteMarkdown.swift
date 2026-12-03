import Foundation

/// Markdown-lite for a note body.
///
/// A meeting note is written by the on-device model in a few fixed shapes:
/// `## Heading`, `- bullet`, `- [ ] task`. The card used to print those marks as
/// typed, so a note opened with a literal `## Summary`. This type sorts each line
/// into one of those shapes and draws it without the marks.
///
/// It is pure on purpose. `classify` has the rules, and the tests read it without a view.
enum NoteMarkdown {
    enum Line: Equatable {
        case blank
        case heading(String)
        case bullet(String)
        case task(done: Bool, text: String)
        case text(String)
    }

    /// Sort one line. Leading spaces are ignored, so a nested bullet is still a bullet.
    static func classify(_ raw: String) -> Line {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty { return .blank }

        // "## Title" is a heading. "#tag" and "#" alone are plain text.
        let hashes = line.prefix(while: { $0 == "#" }).count
        let afterHashes = line.dropFirst(hashes)
        if (1...6).contains(hashes), afterHashes.first == " " {
            return .heading(afterHashes.trimmingCharacters(in: .whitespaces))
        }

        for marker in ["- ", "* ", "• "] where line.hasPrefix(marker) {
            let item = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            for (box, done) in [("[ ]", false), ("[x]", true), ("[X]", true)] where item.hasPrefix(box) {
                let rest = item.dropFirst(box.count)
                if rest.isEmpty || rest.first == " " {
                    return .task(done: done, text: rest.trimmingCharacters(in: .whitespaces))
                }
            }
            return .bullet(item)
        }
        return .text(line)
    }

    /// The body as one `AttributedString`, so a card can still cap it at a line count.
    /// Blank lines are dropped to keep the card short. A heading is bold. A bullet and a
    /// task start with a glyph.
    static func attributed(_ body: String) -> AttributedString {
        var out = AttributedString()
        for line in body.components(separatedBy: .newlines).map(classify) {
            var piece: AttributedString
            switch line {
            case .blank:
                continue
            case .heading(let text):
                piece = inline(text)
                piece.inlinePresentationIntent = .stronglyEmphasized
            case .bullet(let text):
                piece = AttributedString("•  ") + inline(text)
            case .task(let done, let text):
                piece = AttributedString(done ? "☑  " : "☐  ") + inline(text)
            case .text(let text):
                piece = inline(text)
            }
            if !out.characters.isEmpty { out.append(AttributedString("\n")) }
            out.append(piece)
        }
        return out
    }

    /// Inline **bold**, *italic* and `code`. A link keeps its text but loses its target:
    /// the text can come from a meeting, so a card must not offer a click to a stranger's URL.
    /// A string that does not parse comes back as plain text.
    static func inline(_ text: String) -> AttributedString {
        let parsed = (try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        return parsed.transformingAttributes(\.link) { $0.value = nil }
    }
}
