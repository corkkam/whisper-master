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
    /// Page titles of the tabs a browser marks as recording the microphone, keyed
    /// by browser family (`BrowserMeetingProbe.micTabs`). Empty for a browser that
    /// marks no tab, and then `browserTitles` decides as before.
    var micTabTitles: [String: [String]] = [:]
    /// How many browser tabs were read for `micTabTitles`. For the log only.
    var tabsRead = 0
    /// True when `calendarTitle` is an event that has not started yet. It still
    /// names the call, but it is not evidence that a browser on the mic is one.
    var calendarStartsLater = false

    /// What `CallWindowProbe` read in a call app's windows, keyed by family: true
    /// when a control only a joined call shows is on screen, false when every
    /// window was read and none has one. A family that was not read, or could not
    /// be, is absent. Read only where it can change the answer (`gatherEvidence`).
    var inCall: [String: Bool] = [:]

    /// Whether a calendar meeting is running now.
    var calendarInProgress: Bool { calendarTitle != nil && !calendarStartsLater }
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
///   switching tabs or a meeting running over, while the mic does. A native app
///   whose call controls are still on screen (`CallEvidence.inCall`) also keeps
///   it going, and once those controls were seen, their going away ends it after
///   `leftHold` instead of `endHold`.
struct CallDetector {
    enum Event: Equatable {
        case started(DetectedCall)
        case ended
    }

    static let startHold: TimeInterval = 3
    static let endHold: TimeInterval = 15
    /// The end hold once the call's own controls were seen and are gone: the user
    /// pressed Leave, so there is no blip to wait out.
    static let leftHold: TimeInterval = 3

    /// The call seen on the last poll, whether or not it is confirmed yet. Read by
    /// the controller for its log.
    private(set) var candidate: DetectedCall?
    private var candidateSince: Date?
    /// The call announced with `.started`, until `.ended`.
    private(set) var active: DetectedCall?
    private var missingSince: Date?
    /// The call window of the candidate or active call was seen at least once. Only
    /// then is a window with no call control read as "left", because the labels are
    /// English and in another language nothing ever matches.
    private(set) var callShown = false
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
            // A call window on screen settles it: a huddle with nobody talking
            // plays nothing, and was missed when sound was the only test.
            if MeetingAppCatalog.voiceMessageApps.contains(family), !isPlaying(family, in: evidence),
               evidence.inCall[family] != true {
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
            // The browser says which tab holds the mic, so that tab decides and no
            // other tab can: a Meet tab left open does not turn voice typing in
            // another tab into a meeting, and a call behind another tab is found.
            let micTabs = evidence.micTabTitles[id] ?? evidence.micTabTitles[family] ?? []
            if !micTabs.isEmpty {
                if let name = micTabs.lazy.compactMap(MeetingAppCatalog.webMeetingName(inTitle:)).first {
                    return (DetectedCall(name: name, bundleFamily: family, calendarTitle: evidence.calendarTitle), notes)
                }
                // A calendar meeting that is running outranks the voice-page list:
                // a call can be embedded in a document tab.
                if evidence.calendarInProgress {
                    return (DetectedCall(name: "\(browser) call", bundleFamily: family,
                                         calendarTitle: evidence.calendarTitle), notes)
                }
                // A voice assistant answers aloud, so sound proves nothing there.
                if micTabs.allSatisfy(MeetingAppCatalog.isVoicePage(title:)) {
                    note("\(browser) mic tab is a voice page")
                    continue
                }
                // A page nobody listed. It may be a call on a service we do not
                // know, so the sound test still applies.
                if playsAlone(family, in: evidence) {
                    return (DetectedCall(name: "\(browser) call", bundleFamily: family,
                                         calendarTitle: evidence.calendarTitle), notes)
                }
                note("\(browser) mic tab is not a meeting")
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
            if evidence.calendarInProgress || playsAlone(family, in: evidence) {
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
        callShown = false
        notes = []
    }

    /// Feed one poll. Returns an event only on a confirmed transition.
    mutating func update(_ evidence: CallEvidence, ignoring ignored: Set<String> = [],
                         now: Date) -> Event? {
        if let active {
            notes = []
            let window = evidence.inCall[active.bundleFamily]
            if window == true { callShown = true }
            // The call's own app still on the mic, or its call controls still on
            // screen (an app can let go of the mic while muted): the meeting
            // continues, whatever tab is in front and whatever the calendar says.
            if Self.holdsMic(active.bundleFamily, in: evidence) || window == true {
                missingSince = nil
                return nil
            }
            let hold = callShown && window == false ? Self.leftHold : Self.endHold
            let since = missingSince ?? now
            missingSince = since
            guard now.timeIntervalSince(since) >= hold else { return nil }
            self.active = nil
            missingSince = nil
            candidate = nil
            candidateSince = nil
            callShown = false
            return .ended
        }

        let assessment = Self.assess(evidence, ignoring: ignored)
        notes = assessment.notes
        guard let seen = assessment.call else {
            candidate = nil
            candidateSince = nil
            callShown = false
            return nil
        }
        if candidate?.bundleFamily != seen.bundleFamily {
            candidate = seen
            candidateSince = now
            callShown = false
        }
        if evidence.inCall[seen.bundleFamily] == true { callShown = true }
        guard let since = candidateSince, now.timeIntervalSince(since) >= Self.startHold
        else { return nil }
        active = seen
        return .started(seen)
    }
}
