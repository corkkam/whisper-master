---
component: Input
owner: c-input
interface_version: 3
last_verified: 2026-12-10
verified_by: cd whisper-master && swift test --disable-keychain --filter 'HotkeyGestureTests|SelectionContextTests|RefinementDiffTests|CorrectionDetectorTests|TerminalAppsTests|PasteboardSnapshotTests|PasteKeyCodeTests|FnKeyTapTests|EscapeCancelTests'
---
# Input interface

Paths start at `whisper-master/Sources/WhisperMaster/`. A bare file name is in `Input/`.

## Purpose

Turns key presses into recording events, puts finished text into the front app, reads its selection, edits pasted text in place and learns word fixes. It uses AppKit and Accessibility (AX) only.

## Entry points

- `HotkeyManager` (`@MainActor`) takes `.flagsChanged` (monitors and `FnKeyTap`) and emits `Event` (`start`, `stop`, `handsFree`, `toggle`). `HotkeyOption` lists the keys: `fn`, `rightOption`, `leftOption`, `rightCommand`. Methods: `handleFlags`, `setHotkey(_:)`, `resetGesture()`.
- `HotkeyGesture` is the pure recogniser: `press(now:)`, `release(now:)`, `flush(now:)`, `reset()`.
- `ModifierChord.command` is the fn + control chord. `ModifierChordMonitor` emits `.engaged` and `.released`.
- `FnKeyTap`, the one tap, swallows the Globe key while fn is ours (pure `shouldSwallow`) and Esc per `EscapeCancel` (pure `decide`, `armed`). Only `AppDelegate.reconcileFnKeyTap()` creates it.
- `FnKeyBehavior` undoes an older build's recorded `AppleFnUsageType` write (pure `restoreStep`).
- `TextInjector` (actor): `inject`, `pressCommandV(keyCode:)`, `deleteBackward`, `moveLeft`.
- `PasteboardSnapshot` (main actor): `capture(from:maxBytes:budget:)` and `restore(to:ifChangeCountIs:)`. A capture is `.empty`, `.items` or `.unrestorable(string:)`.
- `PasteKeyCode`: `resolve(translate:)` (pure) and `current()` (main actor).
- `FocusedElementInspector`: `editableTarget()`, `focusHasNoTextTarget()`, `focusedElement()`.
- `InPlaceRefiner.apply(pasted:refined:element:injector:)` and `RefinementDiff.plan` and `caretEdit`.
- `TerminalApps`: `bundleIDs`, `isTerminal(bundleID:)`, `frontmostIsTerminal()`, `secureKeyboardEntryEnabled()`.
- `SelectionReader`, `SelectionContext` and `SelectionCapture` (`begin`, `take`, `settle`).
- `CorrectionDetector.detectSingleWordReplacement` and `CorrectionLearner.watch`.

## Inputs and outputs

- In: modifier-key events, the front app's AX tree, the pasteboard, the finished transcript.
- Out: recording events, synthesized key events, text in the front app, `SelectionContext`, learned word fixes.
- No system setting is written, except that undo.
- The model sees at most 8,000 selection characters. A run of 40 or more repeated characters becomes a placeholder.

## Errors and invariants

- `.start` fires on the key press, never after a delay.
- `stopRecording` must reset the gesture. Toggle mode skips the recogniser.
- Start the recording first, then begin the selection read.
- Set the AX timeout per element, never on the system-wide element.
- `FnKeyTap` needs Accessibility only. `resyncFnState()` ends a hold whose fn release was lost.
- Esc is consumed only while `phase == .recording`, the push-to-talk key is down, no latch holds and the event has its bit. No tap, no Esc cancel.
- Terminals always take the clipboard plus Command-V path.
- Snapshot before the transcript write. Restore only if `changeCount` is unchanged.
- Past 100 MB or 250 ms the snapshot is `.unrestorable`. Never leave the transcript on the clipboard.
- One paste at a time. Send the V key from `PasteKeyCode.current()`, not 0x09.
- `InPlaceRefiner` edits only when the same element has focus, the caret is collapsed and the text before it equals the pasted text. Tail rewrites stop at 80 characters.
- Auto-learn stays conservative: similarity at least 0.3 and at least 3 words.
- Secure Keyboard Entry blocks synthesized keys. Code cannot bypass it.

## Architecture

- One `HotkeyManager` serves push-to-talk. A second serves the optional coding-agent key. `AppDelegate.setupHotkey()` installs the chord monitor without it.
- Chrome and Electron hide the AX tree: selection reads there return unknown.
- `FnKeyTapTests` and `EscapeCancelTests` cover the tap logic. No test covers `TextInjector`, `InPlaceRefiner`, `CorrectionLearner` or a real tap.

## Do not

- Do not read `NSPasteboard` off the main actor. It raises an `NSException`.
- Do not infer intent from the words. Holding the push-to-talk key dictates and nothing else. Call `DayQueryDetector.matches` only in `routeCommandCapture`.
- Do not read a selection in a private app or under secure input. Never persist selection text.
- Do not write `AppleFnUsageType` or `com.apple.HIToolbox` without an owner decision.
- Do not rename a `HotkeyOption` case. The raw value is stored, and a rename resets users to `.fn`.

## Used by

- `App/`: `AppDelegate` builds the managers, the chord monitor and the tap. `AppState` stores `HotkeyOption`. `DictationViewModel` pastes, refines and learns.
- `UI/Settings/` and `UI/Onboarding/` use `FnKeyBehavior`, `ModifierChord` and `HotkeyOption`.
- `Connectors/` uses `TerminalApps`, the selection types and `privateApps`.