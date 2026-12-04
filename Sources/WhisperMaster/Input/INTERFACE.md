---
component: Input
owner: c-input
interface_version: 2
last_verified: 2026-12-04
verified_by: cd whisper-master && swift test --disable-keychain --filter HotkeyGestureTests --filter SelectionContextTests --filter RefinementDiffTests --filter CorrectionDetectorTests --filter TerminalAppsTests --filter PasteboardSnapshotTests --filter PasteKeyCodeTests
---
# Input interface

Bare file names are inside `whisper-master/Sources/WhisperMaster/Input/`.

## Purpose

Turns key presses into recording events. Puts finished text into the front app. Reads the front app's selection, edits pasted text in place, and learns word fixes. It uses AppKit and Accessibility (AX) only.

## Entry points

- `HotkeyManager` (`@MainActor`) watches `.flagsChanged` and emits `Event` (`start`, `stop`, `handsFree`, `toggle`). `HotkeyOption` lists the keys: `fn`, `rightOption`, `leftOption`, `rightCommand`. Methods: `init(hotkey:latchesOnDoubleTap:holdToTalk:onEvent:)`, `setHotkey(_:)`, `resetGesture()`.
- `HotkeyGesture` is the pure recogniser: `press(now:)`, `release(now:)`, `flush(now:)`, `reset()`.
- `ModifierChord.command` is the fn + control chord. `ModifierChordMonitor` emits `.engaged` and `.released`.
- `FnKeyBehavior` reads and writes the system `AppleFnUsageType`: `current`, `claimFnKeyForPushToTalk()`, `restoreSystemFnBehavior()`, `conflictsWithPushToTalk`.
- `TextInjector` (actor): `inject`, `pressCommandV(keyCode:)`, `deleteBackward`, `moveLeft`. The caller passes the key code. Version 2 removed the no-argument `pressCommandV()`.
- `PasteboardSnapshot` (struct, main actor): `capture(from:maxBytes:budget:)` reads every item and type. The result `content` is `.empty`, `.items` or `.unrestorable(string:)`. `restore(to:ifChangeCountIs:)` puts it back.
- `PasteKeyCode`: `resolve(translate:)` is pure. `current()` reads the keyboard layout and runs on the main actor.
- `FocusedElementInspector`: `editableTarget()`, `focusHasNoTextTarget()`, `focusedElement()`, `selectedRange(of:)`, `stringValue(of:)`.
- `InPlaceRefiner.apply(pasted:refined:element:injector:)` and `RefinementDiff.plan` and `caretEdit`.
- `TerminalApps`: `bundleIDs`, `isTerminal(bundleID:)`, `frontmostIsTerminal()`, `secureKeyboardEntryEnabled()`.
- `SelectionReader` (`state(_:)`, `read(_:)`, `.live`), `SelectionContext`, and `SelectionCapture` (`begin`, `take`, `state(in:)`, `settle`).
- `CorrectionDetector.detectSingleWordReplacement(injected:current:)` and `CorrectionLearner.watch(injected:onLearn:)`.

## Inputs and outputs

- In: modifier-key events, the front app's AX tree, the pasteboard, the finished transcript, the keyboard layout.
- Out: recording events, synthesized key events, text in the front app, `SelectionContext`, learned word fixes. A paste leaves the user's clipboard as it was.
- The model sees at most 8,000 selection characters. A run of 40 or more repeated characters becomes a placeholder.
- The system key setting `AppleFnUsageType` is the one system value this folder writes. It goes through `CFPreferences`.

## Errors and invariants

- `.start` fires on the key press, never after a delay.
- `stopRecording` must reset the gesture. Toggle mode skips the recogniser.
- Start the recording first, then begin the selection read.
- Set the AX timeout per element, never on the system-wide element.
- Re-read `AppleFnUsageType` after a write. Never report unverified success.
- Claim the Globe key once, only when the user chose fn, and record the old value. The claim runs after sign-in.
- Terminals always take the clipboard plus Command-V path.
- Take the `PasteboardSnapshot` before the transcript is written. Restore only when `changeCount` is still the one the transcript write left. A changed count means the person copied something: restore nothing.
- The snapshot keeps every item and type up to 100 MB and 250 ms. Past a limit it is `.unrestorable`: restore the plain string if there is one, else clear. No case leaves the transcript on the clipboard.
- One paste runs at a time. The next paste waits for the first to restore before it snapshots.
- Send the V key that the layout gives (`PasteKeyCode.current()`), not a fixed 0x09. Resolve it on the main actor.
- Log the size and the time of a snapshot. Never log its content.
- `InPlaceRefiner` edits only when the same element has focus, the caret is collapsed, and the text before the caret equals the pasted text. Tail rewrites stop at 80 characters.
- Auto-learn stays conservative: similarity at least 0.3 and at least 3 words.
- Secure Keyboard Entry blocks synthesized keys. Code cannot bypass it.

## Architecture

- `HotkeyManager` feeds raw flag changes into `HotkeyGesture`, which decides the event.
- One `HotkeyManager` serves push-to-talk. A second one serves the optional coding-agent key.
- The chord monitor is separate. `AppDelegate.setupHotkey()` installs it with no dependence on the agent key.
- After dictation, `TextInjector` pastes the text. `InPlaceRefiner` may then rewrite it through AX.
- `CorrectionLearner` polls the field after a paste and reports one fixed word.
- Chrome and Electron hide the AX tree, so selection reads there return unknown.
- No test covers `FnKeyBehavior`, `TextInjector`, `InPlaceRefiner`, `ModifierChordMonitor` or `CorrectionLearner`. Check them by hand.

## Do not

- Do not read `NSPasteboard` off the main actor. Two threads reading it raised an `NSException` and once crashed the process (measured 2026-12-04).
- Do not persist `hidePillWhenIdle`. `autoPasteEnabled` and `soundEnabled` persist.
- Do not infer intent from the words. Holding the push-to-talk key dictates and nothing else.
- Do not call `DayQueryDetector.matches` outside `routeCommandCapture`.
- Do not read a selection in a private app or under secure input. Never persist selection text.
- Do not reuse the defaults key `WhisperMaster.dayQueryHotkey.v1`.
- Do not rename a `HotkeyOption` case. The raw value is stored, and a rename resets users to `.fn`.
- Do not run blanket `swiftformat`. Use `@MainActor` for AppKit code.

## Used by

- `whisper-master/Sources/WhisperMaster/App/`: `AppDelegate` builds the managers and the chord monitor. `AppState` stores `HotkeyOption`. `DictationViewModel` pastes, refines and learns.
- `whisper-master/Sources/WhisperMaster/UI/Settings/` and `whisper-master/Sources/WhisperMaster/UI/Onboarding/` use `FnKeyBehavior`, `ModifierChord` and `HotkeyOption`.
- `whisper-master/Sources/WhisperMaster/Connectors/` uses `TerminalApps`, the selection types and `privateApps`.
