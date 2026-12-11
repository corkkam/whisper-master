import Foundation

/// Which apps count as "a call is happening" when they hold the microphone, and
/// what to call them on the notch.
///
/// **An allowlist, never "any app using the mic".** Voice memos, a browser
/// dictation box and our own dictation all open the mic too; offering to take
/// meeting notes for those is noise. A browser is a meeting only when one of its
/// window titles names a meeting service (`BrowserMeetingProbe`), or when it is
/// also playing sound, or when a calendar meeting is in progress. This is why
/// browsers are listed separately.
enum MeetingAppCatalog {
    /// Native meeting apps by bundle id. Matched by prefix, because Core Audio
    /// often reports a helper (`us.zoom.xos.ZoomAudioDevice`, `…Helper`) rather
    /// than the app itself.
    static let nativeApps: [(bundlePrefix: String, name: String)] = [
        ("com.tinyspeck.slackmacgap", "Slack huddle"),
        ("com.microsoft.teams2", "Microsoft Teams"),
        ("com.microsoft.teams", "Microsoft Teams"),
        ("us.zoom.xos", "Zoom"),
        ("com.apple.FaceTime", "FaceTime"),
        ("com.cisco.webexmeetingsapp", "Webex"),
        ("com.webex.meetingmanager", "Webex"),
        // The four below and the newer browsers come from another app's list,
        // which was lowercased. The match is case-sensitive and their casing is
        // unverified: check the `mic holders` log line on a real call.
        ("Cisco-Systems.Spark", "Webex"),
        ("com.hnc.Discord", "Discord"),
        ("app.tuple.app", "Tuple"),
        ("com.electron.dialpad", "Dialpad"),
        ("io.aircall.phone", "Aircall"),
        ("net.whatsapp.WhatsApp", "WhatsApp call"),
        ("ru.keepcoder.Telegram", "Telegram call"),
    ]

    /// Native apps that also open the mic to record a voice message, which can run
    /// well past `CallDetector.startHold`. For these, holding the mic is not
    /// enough: the same app must also be playing audio, which a call does (the
    /// other side) and recording a message does not.
    static let voiceMessageApps: Set<String> = [
        "com.tinyspeck.slackmacgap",
        "net.whatsapp.WhatsApp",
        "ru.keepcoder.Telegram",
    ]

    /// Browsers whose tabs may hold a web meeting. Chrome-family browsers render
    /// audio from helper processes (`com.google.Chrome.helper`), so this is a
    /// prefix match too.
    static let browsers: [String] = [
        "com.google.Chrome",
        "org.chromium.Chromium",
        "company.thebrowser.Browser",
        "company.thebrowser.dia",
        "ai.perplexity.comet",
        "com.openai.atlas",
        "app.zen-browser.zen",
        "com.apple.Safari",
        "com.apple.WebKit",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "org.mozilla.firefox",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
    ]

    /// What to call a browser on the notch. Safari plays from
    /// `com.apple.WebKit.GPU`, so its family is `com.apple.WebKit`.
    private static let browserNames: [String: String] = [
        "com.google.Chrome": "Chrome",
        "com.apple.Safari": "Safari",
        "com.apple.WebKit": "Safari",
        "company.thebrowser.Browser": "Arc",
        "company.thebrowser.dia": "Dia",
        "org.chromium.Chromium": "Chromium",
        "ai.perplexity.comet": "Comet",
        "com.openai.atlas": "Atlas",
        "app.zen-browser.zen": "Zen",
        "com.operasoftware.Opera": "Opera",
        "com.vivaldi.Vivaldi": "Vivaldi",
        "com.microsoft.edgemac": "Edge",
        "com.brave.Browser": "Brave",
        "org.mozilla.firefox": "Firefox",
    ]

    /// A Google Meet tab title. Two shapes, either one is enough:
    /// - "Meet", then a dash, then a space. The dash can be a hyphen, an en dash
    ///   (U+2013) or an em dash (U+2014), because Meet uses the dash of the page
    ///   language.
    /// - The room code, three, four and three lowercase letters joined by hyphens.
    private static let meetTitlePattern =
        #"(?i:\bmeet\s*[-\x{2013}\x{2014}]\s)|\b[a-z]{3}-[a-z]{4}-[a-z]{3}\b"#

    /// Window-title fragments that mark a web meeting, with the name to show.
    /// Checked case-insensitively against every window title of a browser that
    /// holds the mic. Google Meet also has `meetTitlePattern`.
    static let webMeetingTitles: [(fragment: String, name: String)] = [
        ("meet.google.com", "Google Meet"),
        ("Google Meet", "Google Meet"),
        ("Microsoft Teams", "Microsoft Teams"),
        ("Zoom Meeting", "Zoom"),
        ("Zoom Workplace", "Zoom"),
        ("Webex", "Webex"),
        ("Whereby", "Whereby"),
        ("Jitsi Meet", "Jitsi Meet"),
        ("Amazon Chime", "Amazon Chime"),
        ("GoTo Meeting", "GoTo Meeting"),
        ("RingCentral", "RingCentral"),
        ("Huddle", "Slack huddle"),
        ("Discord", "Discord"),
    ]

    /// The display name for a native meeting app, or nil when the bundle is not one.
    static func nativeName(for bundleID: String) -> String? {
        nativeApps.first { bundleID.hasPrefix($0.bundlePrefix) }?.name
    }

    /// The prefix that identifies this app's family, used to find every process
    /// to tap for its audio.
    static func family(of bundleID: String) -> String? {
        if let native = nativeApps.first(where: { bundleID.hasPrefix($0.bundlePrefix) }) {
            return native.bundlePrefix
        }
        return browsers.first { bundleID.hasPrefix($0) }
    }

    static func isBrowser(_ bundleID: String) -> Bool {
        browsers.contains { bundleID.hasPrefix($0) }
    }

    /// The short name of a browser family: "Chrome", "Safari", or "Browser" when
    /// the family has no short name.
    static func browserName(of family: String) -> String {
        browserNames[family] ?? "Browser"
    }

    /// The meeting service a browser window title names, or nil.
    static func webMeetingName(inTitle title: String) -> String? {
        if title.range(of: meetTitlePattern, options: .regularExpression) != nil {
            return "Google Meet"
        }
        return webMeetingTitles.first {
            title.range(of: $0.fragment, options: .caseInsensitive) != nil
        }?.name
    }

    // MARK: - The tab that holds the mic

    /// What a Chromium browser appends to the accessible name of a tab that is
    /// recording, in English. Compared with a whole " - " segment, lowercased.
    /// "Camera or microphone recording" is the older single label.
    private static let micTabStatuses: Set<String> = [
        "microphone recording",
        "camera and microphone recording",
        "camera or microphone recording",
    ]

    /// The other states a Chromium tab name can end with. They are cut from the
    /// title, and none of them says the tab holds the mic.
    private static let otherTabStatuses: Set<String> = [
        "audio playing", "audio muted", "camera recording",
    ]

    /// Splits a browser tab name (or window title) into the page title and
    /// whether the browser marks that tab as recording the microphone.
    ///
    /// Chrome, Edge and Brave name a tab "<page title> - Microphone recording",
    /// so the tab on the mic is known even when it is behind another tab. The
    /// labels are English: a browser in another language marks nothing here, and
    /// `CallDetector` then decides from window titles as before. The first segment
    /// is never read as a status, so a page titled "Microphone recording" is a page.
    static func tabState(ofTitle raw: String) -> (title: String, holdsMic: Bool) {
        let parts = raw.components(separatedBy: " - ")
        var holdsMic = false
        var cut = parts.count
        for (index, part) in parts.enumerated().dropFirst() {
            let status = part.trimmingCharacters(in: .whitespaces).lowercased()
            if micTabStatuses.contains(status) {
                holdsMic = true
                cut = min(cut, index)
            } else if otherTabStatuses.contains(status) {
                cut = min(cut, index)
            }
        }
        return (parts[..<cut].joined(separator: " - "), holdsMic)
    }

    /// Site names of pages that open the mic for something other than a call: a
    /// voice assistant, voice typing, a mic test. Lowercased. Used only when the
    /// browser itself marks the tab as the one recording, so the list cannot hide
    /// a call that runs in another tab.
    static let voicePageTitles: Set<String> = [
        "chatgpt", "gemini", "google gemini", "claude", "perplexity", "copilot",
        "microsoft copilot", "grok", "google translate", "google docs", "google slides",
        "mic test", "microphone test", "online mic test",
    ]

    /// Whether a tab title names a page that uses the mic without being a call.
    /// The site name is the whole first or last " - " segment, so "Claude" is a
    /// voice page and "Sync with Claude and Priya" is not.
    static func isVoicePage(title: String) -> Bool {
        let parts = title.components(separatedBy: " - ")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return [parts.first, parts.last].compactMap { $0 }.contains(where: voicePageTitles.contains)
    }

    // MARK: - The call window

    /// Native apps whose call window `CallWindowProbe` can read. The rules below
    /// come from Anarlog (MIT, `crates/detect/src/meeting_ax/node.rs` and
    /// `meeting_automation/matching.rs`), which ships them. Not verified here on a
    /// real call yet. FaceTime, WhatsApp, Telegram and Discord have no rule.
    static let callUIFamilies: Set<String> = [
        "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams",
        "com.tinyspeck.slackmacgap",
        "com.cisco.webexmeetingsapp", "com.webex.meetingmanager", "Cisco-Systems.Spark",
    ]

    /// Whether one Accessibility element of `family`'s windows shows that a call
    /// has been joined: a control the call has and its lobby does not (Leave,
    /// Hang up, End huddle), or the call window itself.
    static func isCallControl(family: String, role: String?, labels: [String], identifier: String?) -> Bool {
        let labels = Set(labels.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        let button = role == "AXButton" || role == "AXMenuItem" || role == "AXPopUpButton"
        switch family {
        case "us.zoom.xos":
            return identifier == "zm.meeting.window.main"
                || button && !labels.isDisjoint(with: ["leave", "leave meeting", "end meeting"])
        case "com.microsoft.teams2", "com.microsoft.teams":
            // The toolbar is in both the call window and its compact view.
            return role == "AXToolbar" && !labels.isDisjoint(with: ["meeting controls", "calling controls"])
                || button && labels.contains("hang up")
        case "com.tinyspeck.slackmacgap":
            return button && !labels.isDisjoint(with: ["leave huddle", "end huddle"])
        case "com.cisco.webexmeetingsapp", "com.webex.meetingmanager", "Cisco-Systems.Spark":
            // The pre-join screen sits in the same kind of window, without this button.
            return button && (identifier == "callControl_end"
                || !labels.isDisjoint(with: ["leave meeting", "end meeting",
                                             "leave meeting or end meeting for everyone"]))
        default:
            return false
        }
    }
}
