---
component: Input
owner: c-input
interface_version: 2
last_verified: 2026-11-27
verified_by: cd whisper-master && swift test --filter HotkeyGestureTests --filter SelectionContextTests --filter RefinementDiffTests --filter CorrectionDetectorTests --filter TerminalAppsTests
---
# Input interface

Bare file names are inside `whisper-master/Sources/WhisperMaster/Input/`.

## Purpose

Turns key presses into recording events. Puts finished text into the front app. Reads the front app's selection, edits pasted text in place, and learns word fixes. It uses AppKit and Accessibility (AX) only.

## Entry points

- `HotkeyManager` (`@MainActor`) takes `.flagsChanged` from the NSEvent monitors and from `FnKeyTap`, and emits `Event` (`start`, `stop`, `handsFree`, `toggle`). `HotkeyOption` lists the keys: `fn`, `rightOption`, `leftOption`, `rightCommand`. Methods: `init(hotkey:latchesOnDoubleTap:holdToTalk:installMonitors:onEvent:)`, `handleFlags(keyCode:flags:now:stamp:)`, `setHotkey(_:)`, `resetGesture()`.
- `HotkeyGesture` is the pure recogniser: `press(now:)`, `release(now:)`, `flush(now:)`, `reset()`.
- `ModifierChord.command` is the fn + control chord. `ModifierChordMonitor` emits `.engaged` and `.released`. It has the same `handleFlags(keyCode:flags:now:stamp:)` entry, and `onMonitorSawFn`.
- `FnKeyTap` swallows the Globe key while it is ours: `start(onFlags:onResumed:)`, `stop()`, `startedAt`, and the pure `shouldSwallow(type:keyCode:fnIsOwned:)`. `FnKeyTapStatus` (`notNeeded`, `live`, `needsAccessibility`, `failed`) is what Settings shows. Only `AppDelegate.reconcileFnKeyTap()` creates it.
- `FnKeyBehavior` reads the system `AppleFnUsageType` (`current`) and undoes an older build's recorded write: `restoreSystemFnBehavior()`, `restoreStep(claimed:previous:current:)`, `claimedPreviousBehavior`, `openKeyboardSettings()`. It writes no new claim.
- `TextInjector` (actor): `inject`, `pressCommandV`, `deleteBackward`, `moveLeft`.
- `FocusedElementInspector`: `editableTarget()`, `focusHasNoTextTarget()`, `focusedElement()`, `selectedRange(of:)`, `stringValue(of:)`.
- `InPlaceRefiner.apply(pasted:refined:element:injector:)` and `RefinementDiff.plan` and `caretEdit`.
- `TerminalApps`: `bundleIDs`, `isTerminal(bundleID:)`, `frontmostIsTerminal()`, `secureKeyboardEntryEnabled()`.
- `SelectionReader` (`state(_:)`, `read(_:)`, `.live`), `SelectionContext`, and `SelectionCapture` (`begin`, `take`, `state(in:)`, `settle`).
- `CorrectionDetector.detectSingleWordReplacement(injected:current:)` and `CorrectionLearner.watch(injected:onLearn:)`.

## Inputs and outputs

- In: modifier-key events, the front app's AX tree, the pasteboard, the finished transcript.
- Out: recording events, synthesized key events, text in the front app, `SelectionContext`, learned word fixes. `FnKeyTap` consumes the fn key's `flagsChanged` events while fn is a hotkey (needs Accessibility).
- The model sees at most 8,000 selection characters. A run of 40 or more repeated characters becomes a placeholder.
- This folder writes no system setting. The one exception is the undo of an older build's recorded `AppleFnUsageType` write, which goes through `CFPreferences`.

## Errors and invariants

- `.start` fires on the key press, never after a delay.
- `stopRecording` must reset the gesture. Toggle mode skips the recogniser.
- Start the recording first, then begin the selection read.
- Set the AX timeout per element, never on the system-wide element.
- `FnKeyTap` swallows only `flagsChanged` with key code 63, only while fn is the push-to-talk key or the effective coding-agent key. It never exists while Accessibility is off.
- The NSEvent monitors stay installed as the fallback. `handleFlags` drops an event whose raw stamp is older than the last. An equal stamp passes, and the edge guards drop a true repeat.
- A lost fn release must end a hold-to-talk recording: `resyncFnState()` feeds a release after a re-enable and on each tick while recording.
- Not verified on hardware yet: that the tap keeps the emoji picker closed. Do not report it fixed before a person has pressed the real keys on the Dev build.
- Terminals always take the clipboard plus Command-V path.
- `InPlaceRefiner` edits only when the same element has focus, the caret is collapsed, and the text before the caret equals the pasted text. Tail rewrites stop at 80 characters.
- Auto-learn stays conservative: similarity at least 0.3 and at least 3 words.
- Secure Keyboard Entry blocks synthesized keys. Code cannot bypass it.

## Architecture

- `HotkeyManager` feeds raw flag changes into `HotkeyGesture`, which decides the event. `AppDelegate.feedFlags` hands each swallowed fn event to both managers and the chord monitor.
- One `HotkeyManager` serves push-to-talk. A second one serves the optional coding-agent key.
- The chord monitor is separate. `AppDelegate.setupHotkey()` installs it with no dependence on the agent key.
- After dictation, `TextInjector` pastes the text. `InPlaceRefiner` may then rewrite it through AX.
- `CorrectionLearner` polls the field after a paste and reports one fixed word.
- Chrome and Electron hide the AX tree, so selection reads there return unknown.
- `FnKeyTapTests` covers the swallow decision, the stamp guard, the chord through `handleFlags`, the resync release and `restoreStep`. No test covers `TextInjector`, `InPlaceRefiner` or `CorrectionLearner`, and none opens a real tap. Check them by hand.

## Do not

- Do not infer intent from the words. Holding the push-to-talk key dictates and nothing else.
- Do not call `DayQueryDetector.matches` outside `routeCommandCapture`.
- Do not read a selection in a private app or under secure input. Never persist selection text.
- Do not reuse the defaults key `WhisperMaster.dayQueryHotkey.v1`.
- Do not write `AppleFnUsageType`, write `com.apple.HIToolbox`, or call `TISUpdateFnUsageType` without a new owner decision.
- Do not rename a `HotkeyOption` case. The raw value is stored, and a rename resets users to `.fn`.
- Do not run blanket `swiftformat`. Use `@MainActor` for AppKit code.

## Used by

- `whisper-master/Sources/WhisperMaster/App/`: `AppDelegate` builds the managers, the chord monitor and the Globe-key tap. `AppState` stores `HotkeyOption`. `DictationViewModel` pastes, refines and learns.
- `whisper-master/Sources/WhisperMaster/UI/Settings/` and `whisper-master/Sources/WhisperMaster/UI/Onboarding/` use `FnKeyBehavior`, `ModifierChord` and `HotkeyOption`.
- `whisper-master/Sources/WhisperMaster/Connectors/` uses `TerminalApps`, the selection types and `privateApps`.
