import AppKit
import ApplicationServices

/// Reads browser window titles, so a browser holding the mic can be told apart
/// as "Google Meet" rather than a voice search.
///
/// Uses the Accessibility grant the app already holds for pasting; without it
/// this returns nothing. A browser exposes the **front tab** of each window as its
/// title, so a Meet tab behind another tab is missed. `CallDetector` then falls
/// back to a calendar meeting, or to sound playing from the browser.
/// Read-only, and only called for browsers already on the mic, never on a timer
/// of its own.
enum BrowserMeetingProbe {
    /// The app that owns the windows of a browser family. Safari plays its sound
    /// from `com.apple.WebKit.GPU`, so its family is `com.apple.WebKit`. That
    /// process has no windows. Safari itself does.
    static func windowOwner(ofFamily family: String) -> String {
        family == "com.apple.WebKit" ? "com.apple.Safari" : family
    }

    /// Window titles for every running app in `family` (a bundle prefix).
    static func windowTitles(family: String) -> [String] {
        guard AXIsProcessTrusted() else { return [] }
        let owner = windowOwner(ofFamily: family)
        let apps = NSWorkspace.shared.runningApplications.filter {
            guard let id = $0.bundleIdentifier else { return false }
            return id == owner || id.hasPrefix(owner + ".") && !id.contains("helper")
        }
        return apps.flatMap { titles(pid: $0.processIdentifier) }
    }

    private static func titles(pid: pid_t) -> [String] {
        let app = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement]
        else { return [] }
        return windows.compactMap { window in
            var titleValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleValue) == .success
            else { return nil }
            return titleValue as? String
        }
    }

    // MARK: - The tab strip

    /// What one read of a browser's tab strips found. Counts only: titles never
    /// leave this file except the ones marked as recording.
    struct TabScan: Equatable, Sendable {
        /// Page titles of the tabs the browser marks as recording the microphone.
        var micTabTitles: [String] = []
        /// How many tabs were read, for the log.
        var tabsRead = 0
    }

    /// How many elements one window may cost before the search for its tab strip
    /// gives up. Every read is an IPC round trip to the browser.
    private static let nodeBudget = 160
    private static let searchDepth = 6

    /// The tabs of every window of `family` that the browser marks as recording
    /// the microphone ("<title> - Microphone recording", `MeetingAppCatalog.tabState`).
    ///
    /// The tab strip is the browser's own interface, so it is readable without
    /// asking the browser to expose its pages (`AXManualAccessibility` is never
    /// set, and page content is never read: the search stops at a web area). Window
    /// titles carry the same mark for the front tab, so they are read too.
    /// Empty without the Accessibility grant, in a browser that marks no tab
    /// (Safari, Firefox, Arc) and in a browser that is not in English.
    static func micTabs(family: String) -> TabScan {
        guard AXIsProcessTrusted() else { return TabScan() }
        let owner = windowOwner(ofFamily: family)
        let apps = NSWorkspace.shared.runningApplications.filter {
            guard let id = $0.bundleIdentifier else { return false }
            return id == owner || id.hasPrefix(owner + ".") && !id.contains("helper")
        }
        var scan = TabScan()
        for running in apps {
            let app = AXUIElementCreateApplication(running.processIdentifier)
            // Per element, never on the system-wide one: that would be process-wide.
            AXUIElementSetMessagingTimeout(app, 0.25)
            guard let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for window in windows {
                var names = tabNames(in: window)
                scan.tabsRead += names.count
                if let title = value(window, kAXTitleAttribute) as? String { names.append(title) }
                for name in names {
                    let state = MeetingAppCatalog.tabState(ofTitle: name)
                    if state.holdsMic, !scan.micTabTitles.contains(state.title) {
                        scan.micTabTitles.append(state.title)
                    }
                }
            }
        }
        return scan
    }

    /// The accessible names of the tabs in one window: the radio buttons of its
    /// first tab group, found breadth first within a node budget.
    private static func tabNames(in window: AXUIElement) -> [String] {
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var visited = 0
        while !queue.isEmpty, visited < nodeBudget {
            let (element, depth) = queue.removeFirst()
            visited += 1
            let role = value(element, kAXRoleAttribute) as? String
            // Page content is not ours to read, and it is where the tree gets big.
            if role == "AXWebArea" { continue }
            if role == (kAXTabGroupRole as String) {
                return radioButtonNames(under: element, depth: 0)
            }
            guard depth < searchDepth,
                  let children = value(element, kAXChildrenAttribute) as? [AXUIElement]
            else { continue }
            queue.append(contentsOf: children.map { ($0, depth + 1) })
        }
        return []
    }

    /// Tabs sit directly under the tab group, or one level down inside a tab
    /// group the user made.
    private static func radioButtonNames(under element: AXUIElement, depth: Int) -> [String] {
        guard let children = value(element, kAXChildrenAttribute) as? [AXUIElement] else { return [] }
        var names: [String] = []
        for child in children.prefix(200) {
            let role = value(child, kAXRoleAttribute) as? String
            if role == (kAXRadioButtonRole as String) {
                let name = (value(child, kAXTitleAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? (value(child, kAXDescriptionAttribute) as? String)
                if let name { names.append(name) }
            } else if depth < 2, role != "AXWebArea" {
                names.append(contentsOf: radioButtonNames(under: child, depth: depth + 1))
            }
        }
        return names
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success
        else { return nil }
        return result
    }
}
