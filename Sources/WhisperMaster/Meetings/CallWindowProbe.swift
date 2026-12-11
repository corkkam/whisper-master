import AppKit
import ApplicationServices

/// Reads a native call app's windows to tell a joined call from an app that only
/// holds the mic: a lobby, a voice message, a mic test. A call shows a control
/// nothing else does (Leave meeting, Hang up, Leave huddle), and its going away is
/// the user pressing Leave. This is the signal Wispr Flow and Anarlog use.
///
/// Read-only: nothing is set on the other app, `AXManualAccessibility` included.
/// Labels are English (`MeetingAppCatalog.isCallControl`), so in another language
/// nothing matches and the answer is `false` or `nil`, never a confirmed call.
/// `CallDetector` therefore treats only `true` as evidence on its own, and `false`
/// only for a call whose controls it has already seen in this language.
/// Called off the main actor, only for apps in `MeetingAppCatalog.callUIFamilies`.
enum CallWindowProbe {
    /// Elements read per app before the answer is "unknown". Each is one IPC
    /// round trip (`AXUIElementCopyMultipleAttributeValues`).
    private static let nodeBudget = 3000
    private static let searchDepth = 30
    /// The whole read gives up after this, so a busy app cannot stall the poll.
    private static let timeBudget: TimeInterval = 1.5

    /// True: a control only a joined call shows is on screen. False: every window
    /// was read in full and none has one. Nil: unknown (no Accessibility grant, not
    /// running, an app this probe does not know, or the read ran out of budget).
    static func inCall(family: String) -> Bool? {
        guard MeetingAppCatalog.callUIFamilies.contains(family), AXIsProcessTrusted() else { return nil }
        let apps = NSWorkspace.shared.runningApplications.filter {
            guard let id = $0.bundleIdentifier else { return false }
            return id.hasPrefix(family) && !id.lowercased().contains("helper")
        }
        guard !apps.isEmpty else { return nil }
        let deadline = Date().addingTimeInterval(timeBudget)
        var complete = true
        for running in apps {
            let app = AXUIElementCreateApplication(running.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.25)
            var windowsValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue) == .success,
                  let windows = windowsValue as? [AXUIElement]
            else { complete = false; continue }
            for window in windows {
                switch search(window, family: family, deadline: deadline) {
                case .found: return true
                case .incomplete: complete = false
                case .absent: break
                }
            }
        }
        return complete ? false : nil
    }

    private enum Search { case found, absent, incomplete }

    /// Role, title, description, identifier, children: one round trip per element.
    private static let attributes = [
        kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXIdentifierAttribute, kAXChildrenAttribute,
    ] as CFArray

    /// Breadth first, so the toolbar of a call window is reached before the
    /// depths of a chat history.
    private static func search(_ window: AXUIElement, family: String, deadline: Date) -> Search {
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var next = 0
        while next < queue.count {
            if next >= nodeBudget || Date() > deadline { return .incomplete }
            let (element, depth) = queue[next]
            next += 1
            AXUIElementSetMessagingTimeout(element, 0.25)
            var valuesRef: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, [], &valuesRef) == .success,
                  let values = valuesRef as? [Any], values.count == 5
            else { continue }
            let role = values[0] as? String
            let labels = [values[1], values[2]].compactMap { $0 as? String }
            let identifier = values[3] as? String
            if MeetingAppCatalog.isCallControl(family: family, role: role, labels: labels, identifier: identifier),
               isShown(element) {
                return .found
            }
            if depth < searchDepth, let children = values[4] as? [AXUIElement] {
                queue.append(contentsOf: children.map { ($0, depth + 1) })
            }
        }
        return .absent
    }

    /// Enabled and with a size. Web apps keep controls they are not showing in the
    /// tree, and a hidden Leave button is not a call.
    private static func isShown(_ element: AXUIElement) -> Bool {
        var enabled: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabled) == .success,
           (enabled as? Bool) == false {
            return false
        }
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return false }
        var size = CGSize.zero
        guard AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return false }
        return size.width > 0 && size.height > 0
    }
}
