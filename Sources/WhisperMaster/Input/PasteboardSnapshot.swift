import AppKit

/// What was on a pasteboard before the app borrowed it for a ⌘V paste, kept so it can be put
/// back. Every item and every type of each item, not just the string: a copied image, a file or
/// rich text used to be replaced by plain text on restore, or by nothing.
///
/// **Read on the main actor, never off it.** Measured on 2026-12-04: `NSPasteboard` raises an
/// `NSException` from `_updateTypeCacheIfNeeded` (and once crashed the process with SIGSEGV)
/// when one thread reads it while another does, and AppKit reads the general pasteboard on the
/// main thread by itself (menu validation, Services). A detached read raced against a timer would
/// therefore be a crash in the field, so the 250 ms budget is checked between types instead.
/// shortcut: one `data(forType:)` that hangs (an owner app that is stuck) still holds the main
/// actor, as `pasteboard.string(forType:)` did before. Upgrade when a hang shows up in a trace.
struct PasteboardSnapshot {
    struct Entry: Equatable {
        let type: NSPasteboard.PasteboardType
        let data: Data
    }

    enum Content {
        /// Nothing was on the pasteboard. Restoring clears it.
        case empty
        /// Every readable type of every item, in the order the owner offered them, plus the plain
        /// string for the fallback when `writeObjects` refuses the items.
        case items([[Entry]], string: String?)
        /// Over a limit, or nothing could be read. Restoring puts back the string, if any.
        case unrestorable(string: String?)
    }

    static let maxBytes = 100_000_000
    static let budget: Duration = .milliseconds(250)

    let content: Content

    /// Read `pasteboard`. Call it before anything is written, or the transcript is saved as the
    /// user's clipboard. Logs the size and the time only, never content.
    @MainActor
    static func capture(
        from pasteboard: NSPasteboard, maxBytes: Int = maxBytes, budget: Duration = budget
    ) -> PasteboardSnapshot {
        let start = ContinuousClock.now
        var bytes = 0
        let content = read(pasteboard, maxBytes: maxBytes, budget: budget, start: start, bytes: &bytes)
        let elapsed = start.duration(to: .now)
        let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        let kind: String
        switch content {
        case .empty: kind = "empty"
        case .items: kind = "items"
        case .unrestorable: kind = "unrestorable"
        }
        Log.app.info("paste snapshot: \(kind, privacy: .public), \(bytes, privacy: .public) bytes, \(ms, privacy: .public) ms")
        return PasteboardSnapshot(content: content)
    }

    @MainActor
    private static func read(
        _ pasteboard: NSPasteboard, maxBytes: Int, budget: Duration,
        start: ContinuousClock.Instant, bytes: inout Int
    ) -> Content {
        guard let pasteboardItems = pasteboard.pasteboardItems, !pasteboardItems.isEmpty else { return .empty }
        var items: [[Entry]] = []
        for item in pasteboardItems {
            var entries: [Entry] = []
            for type in item.types {
                if start.duration(to: .now) >= budget { return .unrestorable(string: pasteboard.string(forType: .string)) }
                guard let data = item.data(forType: type) else { continue }
                bytes += data.count
                if bytes > maxBytes { return .unrestorable(string: pasteboard.string(forType: .string)) }
                entries.append(Entry(type: type, data: data))
            }
            if !entries.isEmpty { items.append(entries) }
        }
        guard !items.isEmpty else { return .unrestorable(string: nil) }
        let string = items.lazy.flatMap { $0 }.first { $0.type == .string }
            .flatMap { String(data: $0.data, encoding: .utf8) }
        return .items(items, string: string)
    }

    /// Put the snapshot back, but only when `changeCount` is still `expected` — the count right
    /// after the transcript was written. A different count means the person copied something in
    /// the meantime, and that copy is theirs. Returns whether it restored. Whatever the case, the
    /// transcript is not left on the pasteboard. `write` stands in for `writeObjects` so a test
    /// can make it refuse, which a real pasteboard almost never does.
    @MainActor
    @discardableResult
    func restore(
        to pasteboard: NSPasteboard, ifChangeCountIs expected: Int,
        write: (([NSPasteboardWriting]) -> Bool)? = nil
    ) -> Bool {
        guard pasteboard.changeCount == expected else { return false }
        pasteboard.clearContents()
        switch content {
        case .empty:
            break
        case .items(let items, let string):
            let objects = items.map { entries -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for entry in entries { item.setData(entry.data, forType: entry.type) }
                return item
            }
            let written = write?(objects) ?? pasteboard.writeObjects(objects)
            if !written, let string { pasteboard.setString(string, forType: .string) }
        case .unrestorable(let string):
            if let string { pasteboard.setString(string, forType: .string) }
        }
        return true
    }
}
