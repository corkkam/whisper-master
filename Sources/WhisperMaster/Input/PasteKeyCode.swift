import Carbon
import CoreGraphics

/// The virtual key that types "v" with ⌘ held, on the layout in use now. A synthesized ⌘V that
/// always sends key 0x09 (the ANSI V position) pastes nothing, or the wrong thing, on a layout
/// that puts V elsewhere: with Dvorak the V is on 0x2F, and 0x09 types a different letter.
/// A layout that keeps QWERTY under ⌘ (Dvorak - QWERTY ⌘) still answers 0x09.
enum PasteKeyCode {
    static let ansiV: CGKeyCode = 0x09

    /// The first key, from 0x09 and then 0 to 127, for which `translate(keyCode, commandDown)`
    /// returns "v" with ⌘ down. 0x09 when none does, as before this existed.
    static func resolve(translate: (CGKeyCode, Bool) -> String?) -> CGKeyCode {
        if translate(ansiV, true) == "v" { return ansiV }
        return (0...127).map { CGKeyCode($0) }.first { translate($0, true) == "v" } ?? ansiV
    }

    /// `resolve` on the current keyboard layout. Main actor only: the Text Input Source calls
    /// are not safe off the main thread.
    @MainActor
    static func current() -> CGKeyCode {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return ansiV }
        let layoutData = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(layoutData) else { return ansiV }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())
        return resolve { keyCode, commandDown in
            var deadKeys: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let modifiers: UInt32 = commandDown ? UInt32(cmdKey >> 8) & 0xFF : 0
            let status = UCKeyTranslate(
                layout, UInt16(keyCode), UInt16(kUCKeyActionDown), modifiers, keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
            return status == noErr && length > 0 ? String(utf16CodeUnits: chars, count: length) : nil
        }
    }
}
