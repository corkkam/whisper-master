import Foundation

/// A call another app is running: what to call it, and which bundle family to
/// tap for its audio.
struct DetectedCall: Equatable, Sendable {
    /// Shown on the notch: "Slack huddle", "Google Meet".
    var name: String
    /// The bundle prefix to tap (`MeetingAppCatalog.family`).
    var bundleFamily: String
    /// The calendar event in progress, when there is one. Becomes the note title.
    var calendarTitle: String?
}

/// One poll's worth of evidence, gathered off the main actor.
struct CallEvidence: Equatable, Sendable {
    /// Bundle ids of every process using an input device right now, our own excluded.
    var micBundleIDs: [String]
    /// Window titles of the browsers among `micBundleIDs`, keyed by bundle id.
    var browserTitles: [String: [String]] = [:]
    /// The calendar meeting in progress, if any.
    var calendarTitle: String?
    /// Bundle ids of every process playing audio right now. Gathered only while an
    /// app that also records voice messages is on the mic
    /// (`MeetingAppCatalog.voiceMessageApps`) or a browser is on the mic. Empty
    /// otherwise.
    var outputBundleIDs: [String] = []
}

/// Turns polled mic evidence into "a call started" and "the call ended".
///
/// Pure and clock-injected so the debounces are tested rather than discovered on a
/// live call. Both debounces exist for a reason seen in real use:
/// - **Start waits `startHold`.** A browser opens the mic for a moment for a
///   permission check. A call holds it. A voice message can hold it longer than
///   any hold worth waiting, so the apps that record them must also be playing
///   audio (`MeetingAppCatalog.voiceMessageApps`): a call plays the other side, a
///   message being recorded plays nothing.
/// - **End waits `endHold`.** Switching headphones, or an app reopening its audio
///   unit after a route change, drops the mic for a second or two. Ending the
///   meeting there would split one meeting into two notes.
/// - **Once started, a call lasts as long as its app holds the mic.** It is not
///   re-detected on every poll: a browser call is *found* by a tab title, a
///   calendar event or sound from the browser, and none of these survives
///   switching tabs or a meeting running over, while the mic does.
struct CallDetector {
    enum Event: Equatable {
        case started(DetectedCall)
        case ended
    }

    static let startHold: TimeInterval = 3
    static let endHold: TimeInterval = 15

    /// The call seen on the last poll, whether or not it is confirmed yet. Read by
    /// the controller for its log.
    private(set) var candidate: DetectedCall?
    private var candidateSince: Date?
    /// The call announced with `.started`, until `.ended`.
    private(set) var active: DetectedCall?
    private var missingSince: Date?
    /// Why each app on the mic was not offered on the last poll, for the log only.
    /// Empty while a call is active.
    private(set) var notes: [String] = []

    /// Which call, if any, this evidence shows. Native apps outrank browsers,
    /// because a browser can hold the mic for something else while the native
    /// app carries the call.
    static func call(in evidence: CallEvidence, ignoring ignored: Set<String> = []) -> DetectedCall? {
        assess(evidence, ignoring: ignored).call
    }

    /// The decision of `call(in:)`, plus one note for each app on the mic that was
    /// not offered, such as "Slack huddle on mic, no output". The notes feed the
    /// log and change nothing.
    static func assess(_ evidence: CallEvidence, ignoring ignored: Set<String> = [])
        -> (call: DetectedCall?, notes: [String]) {
        var notes: [String] = []
        func note(_ text: String) {
            if !notes.contains(text) { notes.append(text) }
        }
        for id in evidence.micBundleIDs {
            guard let name = MeetingAppCatalog.nativeName(for: id),
                  let family = MeetingAppCatalog.family(of: id)
            else { continue }
            if ignored.contains(family) {
                note("\(name) on mic, ignored")
                continue
            }
            if MeetingAppCatalog.voiceMessageApps.contains(family), !isPlaying(family, in: evidence) {
                note("\(name) on mic, no output")
                continue
            }
            return (DetectedCall(name: name, bundleFamily: family, calendarTitle: evidence.calendarTitle), notes)
        }
        for id in evidence.micBundleIDs where MeetingAppCatalog.isBrowser(id) {
            guard let family = MeetingAppCatalog.family(of: id) else { continue }
            let browser = MeetingAppCatalog.browserName(of: family)
            if ignored.contains(family) {
                note("\(browser) on mic, ignored")
                continue
            }
            // A tab title names the service, so it is the better name.
            let titles = evidence.browserTitles[id] ?? evidence.browserTitles[family] ?? []
            if let name = titles.lazy.compactMap(MeetingAppCatalog.webMeetingName(inTitle:)).first {
                return (DetectedCall(name: name, bundleFamily: family, calendarTitle: evidence.calendarTitle), notes)
            }
            // No title names a meeting: the tab is not in front, Accessibility is
            // off, or the service is not listed. A browser on the mic that is the
            // only one playing sound is a call, and so is one on the mic during a
            // calendar meeting.
            if evidence.calendarTitle != nil || playsAlone(family, in: evidence) {
                return (DetectedCall(name: "\(browser) call", bundleFamily: family,
                                     calendarTitle: evidence.calendarTitle), notes)
            }
            note(isPlaying(family, in: evidence)
                 ? "\(browser) on mic, other app playing, no title match"
                 : "\(browser) on mic, no output, no title match")
        }
        return (nil, notes)
    }

    /// Whether any process of `family` is playing sound.
    private static func isPlaying(_ family: String, in evidence: CallEvidence) -> Bool {
        evidence.outputBundleIDs.contains { MeetingAppCatalog.family(of: $0) == family }
    }

    /// Whether `family` is playing sound and no other process is. A browser opens a
    /// silent output stream of its own whenever another app plays, this app reading an
    /// answer aloud included (`Media/CLAUDE.md`), so its output proves nothing then.
    /// Our own bundle id counts as another process on purpose.
    private static func playsAlone(_ family: String, in evidence: CallEvidence) -> Bool {
        isPlaying(family, in: evidence)
            && !evidence.outputBundleIDs.contains { MeetingAppCatalog.family(of: $0) != family }
    }

    /// The family of the call app on the mic, for a meeting started by hand: native
    /// apps first, then browsers, the same order `call(in:)` uses. Nil when none.
    static func micHolderFamily(in bundleIDs: [String]) -> String? {
        let families = bundleIDs.compactMap(MeetingAppCatalog.family(of:))
        return families.first { !MeetingAppCatalog.isBrowser($0) } ?? families.first
    }

    /// Whether any process of `family` is on the mic. Helpers count for their app,
    /// and another call app listed first does not hide it.
    static func holdsMic(_ family: String, in evidence: CallEvidence) -> Bool {
        evidence.micBundleIDs.contains { MeetingAppCatalog.family(of: $0) == family }
    }

    /// Forget the active call and the candidate. The controller calls this when it
    /// could not act on `.started` (a meeting was already running, or detection was
    /// off) and that reason is gone. A call that is still on the mic is then
    /// announced again after `startHold`. Without it, `active` would hide the call
    /// for good.
    mutating func reset() {
        active = nil
        candidate = nil
        candidateSince = nil
        missingSince = nil
        notes = []
    }

    /// Feed one poll. Returns an event only on a confirmed transition.
    mutating func update(_ evidence: CallEvidence, ignoring ignored: Set<String> = [],
                         now: Date) -> Event? {
        if let active {
            notes = []
            // The call's own app still on the mic: the meeting continues, whatever
            // tab is in front and whatever the calendar says.
            if Self.holdsMic(active.bundleFamily, in: evidence) {
                missingSince = nil
                return nil
            }
            let since = missingSince ?? now
            missingSince = since
            guard now.timeIntervalSince(since) >= Self.endHold else { return nil }
            self.active = nil
            missingSince = nil
            candidate = nil
            candidateSince = nil
            return .ended
        }

        let assessment = Self.assess(evidence, ignoring: ignored)
        notes = assessment.notes
        guard let seen = assessment.call else {
            candidate = nil
            candidateSince = nil
            return nil
        }
        if candidate?.bundleFamily != seen.bundleFamily {
            candidate = seen
            candidateSince = now
        }
        guard let since = candidateSince, now.timeIntervalSince(since) >= Self.startHold
        else { return nil }
        active = seen
        return .started(seen)
    }
}
