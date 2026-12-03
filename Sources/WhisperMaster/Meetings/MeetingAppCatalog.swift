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
        ("com.hnc.Discord", "Discord"),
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
        "company.thebrowser.Browser",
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
}
