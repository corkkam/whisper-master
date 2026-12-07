import Foundation

/// The Meetings list as data: which notes are meetings, how they group by day, what each row
/// says, and what a search keeps. Pure and Foundation-only, so every rule is tested without a view.
///
/// It reads notes and adds no stored field. A row says only what `MeetingNoteReader` can read
/// from the body, the recording length and the state of the summary.
enum MeetingListModel {
    struct Row: Identifiable, Equatable {
        let id: UUID
        let title: String
        /// "10:02 · 31 min" (`MeetingNoteText.timeLine`).
        let when: String
        /// The first line under "## Summary", with its list mark removed, or nil.
        let summaryLine: String?
        /// "2 to do" for the open items under "## Action items", or nil when none are open.
        let todo: String?
        /// Why the summary is not simply there, or where the meeting was recorded. Nil for a
        /// written summary made on this Mac.
        let stateChip: String?
    }

    struct DayGroup: Identifiable, Equatable {
        /// The start of the day, in the calendar the groups were made with.
        let id: Date
        let title: String
        let rows: [Row]
    }

    /// How long a search waits after the last key before it filters.
    static let searchDebounce: Duration = .milliseconds(200)

    // MARK: - Which notes, in which order

    /// Every live meeting note, newest first by `createdAt`. Not `updatedAt`: a tick on an action
    /// item or a rename changes that, and the list must not reorder under the person's hand.
    static func meetings(in notes: [Note]) -> [Note] {
        notes
            .filter { $0.deletedAt == nil && MeetingNoteReader.isMeetingNote($0) }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id.uuidString < $1.id.uuidString }
    }

    /// Whether `note` holds every word of `query` in its title, its body or its local transcript.
    /// Case and accents are ignored. An empty query keeps everything.
    // shortcut: a plain scan on each filter, no index. A meeting is at most a few hundred KB of
    // transcript. Upgrade if a search over a year of meetings is slow.
    static func matches(_ note: Note, query: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let fields = [note.title, note.body, note.transcript ?? ""]
        return words.allSatisfy { word in
            fields.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    // MARK: - Groups and rows

    /// `notes` (already in order) as day groups. A day is "Today", "Yesterday" or a date, with
    /// the year added for another year.
    static func groups(
        of notes: [Note], inFlight: Set<UUID>, modelInstalled: Bool, now: Date = Date(),
        calendar: Calendar = .current, locale: Locale = .current
    ) -> [DayGroup] {
        var days: [(day: Date, rows: [Row])] = []
        for note in notes {
            let day = calendar.startOfDay(for: note.createdAt)
            let row = row(of: note, inFlight: inFlight, modelInstalled: modelInstalled,
                          locale: locale, timeZone: calendar.timeZone)
            if days.last?.day == day { days[days.count - 1].rows.append(row) } else { days.append((day, [row])) }
        }
        return days.map {
            DayGroup(id: $0.day, title: dayTitle($0.day, now: now, calendar: calendar, locale: locale), rows: $0.rows)
        }
    }

    static func row(of note: Note, inFlight: Set<UUID>, modelInstalled: Bool,
                    locale: Locale = .current, timeZone: TimeZone = .current) -> Row {
        let state = MeetingNoteReader.state(of: note, inFlight: inFlight, modelInstalled: modelInstalled)
        let sections = MeetingNoteReader.sections(of: note.body)
        let open = openItemCount(in: sections)
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return Row(
            id: note.id,
            title: title.isEmpty ? "Meeting" : title,
            when: MeetingNoteText.timeLine(createdAt: note.createdAt, audio: note.audio,
                                           locale: locale, timeZone: timeZone),
            summaryLine: summaryLine(in: sections),
            todo: open > 0 ? "\(open) to do" : nil,
            stateChip: stateChip(for: state))
    }

    /// One chip for the summary's state. A written summary has none, unless the meeting was
    /// recorded on another Mac, which tells the person why there is no recording here.
    static func stateChip(for state: MeetingNoteReader.State) -> String? {
        switch state.kind {
        case .writing: return "Writing summary"
        case .interrupted: return "Summary not finished"
        case .noModel, .tooShort, .nothingClear, .failed, .noSpeech: return "No summary"
        case .written: return state.recordedElsewhere ? "Recorded on another Mac" : nil
        }
    }

    /// The first line of text under "## Summary": the first non-blank line that is not a heading
    /// or a task, with a bullet's mark removed. The footer is never it.
    static func summaryLine(in sections: [MeetingNoteReader.Section]) -> String? {
        let summary = sections.first { !$0.isOwnNotes && $0.heading?.lowercased() == "summary" }
        for line in summary?.lines ?? [] where !line.isFooter {
            switch NoteMarkdown.classify(line.text) {
            case .text(let text), .bullet(let text): return text
            case .blank, .heading, .task: continue
            }
        }
        return nil
    }

    /// Open boxes under "## Action items". A box with no text, and the typed "My notes" block, do not count.
    static func openItemCount(in sections: [MeetingNoteReader.Section]) -> Int {
        sections.filter(\.isActionItems).flatMap(\.lines).reduce(0) { count, line in
            if case .task(false, let text) = NoteMarkdown.classify(line.text), !text.isEmpty { return count + 1 }
            return count
        }
    }

    static func dayTitle(_ day: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "EEE d MMM" : "EEE d MMM y")
        return formatter.string(from: day)
    }
}
