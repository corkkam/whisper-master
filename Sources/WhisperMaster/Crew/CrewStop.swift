import Foundation

/// What the global STOP file says, and whether this app wrote it. The kit writes
/// `stopped <ISO time> <word>` (`crew stop`), and a person or a script may write anything.
/// The app lifts a STOP only when `byApp` is true, so this type fails closed: a missing,
/// empty, unreadable or unparsed file is a STOP that the app did not write.
struct CrewStop: Equatable, Sendable {
    /// When the kit says it stopped. Nil when the line did not parse.
    var at: Date?
    /// The first word after the time, as the kit wrote it. Not a phrase table: the kit writes a free word.
    var word: String
    /// The file holds the exact line that `CrewAgents.stopAll()` saved. The word `app` alone proves nothing,
    /// because `crew stop --global --reason app` writes it too, with its own time.
    var byApp: Bool

    static let wordLimit = 32

    /// The line `stopAll()` writes at `date`, without the newline. The same text is saved in the defaults, and a
    /// STOP is the app's only when the file still holds it.
    static func appLine(at date: Date) -> String { "stopped \(CrewEvent.format(date)) app" }

    /// `text` is the file's first bytes, or nil when it cannot be read. `appLine` is what the app saved.
    static func read(text: String?, appLine: String?) -> CrewStop {
        let line = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tokens = line.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2, tokens[0] == "stopped", let at = CrewEvent.parse(String(tokens[1])) else {
            return CrewStop(at: nil, word: "", byApp: false)
        }
        let word = tokens.count > 2 ? printable(String(tokens[2])) : ""
        let saved = appLine?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CrewStop(at: at, word: word, byApp: saved == line)
    }

    /// The first `wordLimit` printable characters. A control or format character (a terminal escape, a
    /// right-to-left override) is dropped, because the word comes from a file that anything can write.
    static func printable(_ text: String) -> String {
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .surrogate, .privateUse, .unassigned,
                                                    .lineSeparator, .paragraphSeparator]
        let kept = text.unicodeScalars.filter { !hidden.contains($0.properties.generalCategory) }
        return String(String.UnicodeScalarView(kept.prefix(wordLimit)))
    }

    /// The time of a STOP: the clock time on the day of `now`, else the date and the time.
    static func time(_ date: Date, now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.isDate(date, inSameDayAs: now)
        return date.formatted(Date.FormatStyle(
            date: today ? .omitted : .abbreviated, time: .shortened, locale: locale, calendar: calendar, timeZone: timeZone))
    }

    /// The one mono line of a STOP that the app did not write: "Stopped 18:38 \u{B7} account-pin \u{B7} set outside this app".
    func summary(now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        var parts = ["Stopped" + (at.map { " " + Self.time($0, now: now, timeZone: timeZone, locale: locale) } ?? "")]
        if !word.isEmpty { parts.append(word) }
        parts.append("set outside this app")
        return parts.joined(separator: " \u{B7} ")
    }
}
