# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

**The product is named Typing.sucks** (owner decision D1, 2026-11-27). It was called Whisper Master. Only what a user reads changed: the display name, the `.app` file name, the DMG volume and the UI copy. These keep the old name, because renaming one breaks updates or loses user data: the bundle id `app.whispermaster.mac` (and `.dev`), every `WhisperMaster.*` defaults key, Keychain item and Application Support folder, the R2 object names (`WhisperMaster-<version>.zip` and `.dmg`), the feed URLs, the Swift module, target and `PRODUCT_NAME`, the log subsystems, the analytics event names and the repo name.

A standalone macOS menu-bar app prototype for local-first streaming dictation, built on `FluidAudio` + NVIDIA Parakeet. This is the sandbox for evaluating on-device streaming ASR on Apple Silicon.

## Commands

This is an **Xcode project**, generated from `project.yml` by [XcodeGen](https://github.com/yonaskolb/XcodeGen) — `project.yml` is the source of truth; the `.xcodeproj` is git-ignored and regenerated. `Package.swift` is kept so `swift build` still works for quick CLI compile checks, but the shippable `.app` is produced by Xcode.

```bash
# First time / after editing project.yml or adding source files
brew install xcodegen        # one-time
xcodegen generate            # (re)creates WhisperMaster.xcodeproj
open WhisperMaster.xcodeproj # work in Xcode normally

# Quick compile check (no .app bundle)
swift build

# Run the test suite (pure unit tests — fast, no models, no audio)
swift test

# Replay recorded audio through the real streaming pipeline (regression bench)
swift test --filter AudioReplayTests

# Build + sign the distributable .app (xcodegen → xcodebuild → stage)
bash Scripts/bundle.sh                       # → build/Typing.sucks.app (Release, signed "whisper master")
CONFIG=Debug bash Scripts/bundle.sh          # debug-config variant
SIGN_IDENTITY=- bash Scripts/bundle.sh       # ad-hoc instead of the keychain cert

# DMG (chains through bundle.sh)
bash Scripts/make-dmg.sh                # full rebuild + DMG
REBUILD=0 bash Scripts/make-dmg.sh      # repackage existing .app only

# One-shot install: build → quit running instance → replace /Applications/Typing.sucks.app → relaunch
bash Scripts/install.sh
REBUILD=0 bash Scripts/install.sh       # skip rebuild
RELAUNCH=0 bash Scripts/install.sh      # install without launching

# Local test build beside the real app: "Typing.sucks Dev" in /Applications.
# Use this, not `SIGN_IDENTITY=- bundle.sh`, for anything you run: it signs with a
# stable Apple Development identity, so the keychain "Always Allow" survives a
# rebuild. An ad-hoc signature changes every build and re-prompts for every item.
bash Scripts/dev-install.sh

# Ship a Sparkle auto-update — bump CFBundleShortVersionString AND
# CFBundleVersion in Resources/Info.plist first, then:
bash Scripts/release.sh                 # build → sign → appcast → upload to R2
REBUILD=0 bash Scripts/release.sh       # re-upload without rebuilding
```

### Tests

`Tests/WhisperMasterTests/` (SwiftPM test target, declared in `Package.swift`
only — the Xcode app target is untouched). Run with `swift test`.

- **Pure unit tests** — fast, deterministic, no models/network/audio. Cover the
  text-processing pipeline: `FillerWordFilter`, `VocabularyTermParser`,
  `VocabularyPostProcessor`, `CorrectionDetector`, `TranscriptMerger.bestEffort`.
  These run everywhere (CI, fresh clone) and should stay green.
- **`AudioReplayTests`** — a regression *bench*, not a pure unit test. It replays
  real recordings through the actual `FluidAudioStreamingTranscriber` streaming
  path (feeding a file reproduces live streaming exactly — windowing keys off
  absolute sample position) and writes results to `.context/test-audio/results.md`
  (git-ignored scratch). The reference recordings live in
  `Tests/WhisperMasterTests/Fixtures/audio/` (committed: `paragraph-N.m4a` +
  `paragraphs.md`, ~1.2 MB), so the bench runs in any clone / CI. The harness
  **also** scans `.context/test-audio/` so you can drop ad-hoc local recordings
  there without committing them (same-named file: the committed fixture wins). It
  **skips** (never fails) when no recordings are found. Run with
  `swift test --filter AudioReplayTests`. This bench is how the FluidAudio
  streaming-vocabulary corruption bug was found and verified — use it to validate
  any change to the transcription/post-processing pipeline before shipping.

**Text-processing rules that constrain this pipeline** — custom vocabulary as
post-processing (never engine biasing), the ITN rule against summing digit
sequences, and deterministic self-correction collapsing — live in
`Sources/WhisperMaster/Transcription/CLAUDE.md`, next to the code they govern.
Cover any change with `DeterministicITNTests` / `SelfCorrectionCollapserTests`,
and validate it against the audio bench above before shipping.

### Evaluation engine (`eval/text-cleanup/`)

A quality-first eval for the cleanup pipeline: durable logic in Swift, disposable
glue in shell, Claude Code as the judge, with run history on a public dashboard.
Full details: **`.claude/skills/eval-pipeline/SKILL.md`**. Verify any change to the
cleanup pipeline against the real thing via `eval/text-cleanup/run-eval.sh`, or
in-app on a dev build via the **Model Lab** (below), which grades with the same
`EvalScoreKit` rules and exports the same `results.json`.

### Assistant tool-calling bench (`WM_AGENT_TOOL_EVAL`)

The eval above scores *cleanup*. The chord's tool calling has its own bench,
`App/AgentToolEval.swift` — twenty-three spoken commands with the tool each one should
call, run through three generation paths on the real Qwen3-4B, plus one turn that
reads a 460-word tool result (the case where the paths separate). Each command sees the
app's tool pool packed to 16 by `ToolPackRouter`, as the chord does
(`LabToolBench.packed`); `ModelLabTests` fails if the pack drops a case's tool.

```bash
CONFIG=Debug SIGN_IDENTITY=- bash Scripts/bundle.sh
WM_AGENT_TOOL_EVAL=1 "./build/Typing.sucks.app/Contents/MacOS/WhisperMaster"
```

**It must be the app bundle, not `.build/debug/WhisperMaster`.** The SwiftPM binary
dies with `Failed to load the default metallib` — MLX's Metal shaders are a bundle
resource only `xcodebuild` stages. The bench needs the **assistant** model
(`CleanupModel.General.archiveName`, Qwen3-4B-Instruct-2507-4bit since 2026-11-25,
Qwen3-4B-Thinking-2507-4bit from 2026-10-17 to then; ~2.3 GB) installed under
`~/Library/Application Support/FluidAudio/Models/`. **Without it the bench loads the
previous assistant (the Thinking model) if that is on disk**, in that folder or in MLX's
hub cache, because the app does (`CleanupModel.General.installedDirectory`), so read the
`Model loaded from` line before trusting a run; with neither it prints `ABORT` and exits,
so it is safe to run anywhere. **A Mac that has both models runs Instruct.** To bench the
Thinking model, use a build from before 2026-11-25 (the Lab cannot point the shipped slot
at a reasoning row; its tool suite can bench one). To install it
outside the app: `uvx --from huggingface_hub hf download
mlx-community/Qwen3-4B-Instruct-2507-4bit --local-dir "<that dir>/Qwen3-4B-Instruct-2507-4bit"`.
**An ad hoc Release bundle may fail at launch with a dyld error on Sparkle's library
validation.** Copy it to a private folder, `chmod -R u+w` it, and re-sign the copy ad hoc
with the audio-input entitlement and no hardened runtime: `codesign --force --deep --sign -
--entitlements <plist> "<copy>"`.

The three arms are `via clean` (the retired routing, kept as the control),
`hand-rolled` (what ships) and `native` (the chat template's own tools mechanism,
built and tested but **not** wired into production — nothing sets
`AgentLoop.generateNative`).

**Measured 2026-12-22, Qwen3.5-4B against Instruct-2507 (mlx-swift-lm 2.31.3, Release,
dev channel, ad hoc, M4 24 GB, one run per case, both on the same build: Qwen3.5 through
the Lab override, thinking off).** First turn on the 23 cases: hand-rolled **Instruct 19/23,
Qwen3.5 23/23**; via clean 19/23 and 22/23; native 22/23 and **0/23** (every native turn on
Qwen3.5 came back empty; native is unwired, cause not investigated). The grounding turn:
Instruct's hand-rolled answer was graded grounded and Qwen3.5's **ungrounded**. Load at
start: 5.2 for Instruct, 1.1 for Qwen3.5. **Qwen3.5 did not replace Instruct**: see the chain
bench, which is where it lost.

**Measured 2026-11-25, on Instruct-2507 (Release build of this change, ad hoc, M4 24 GB,
one run per case).** The assistant model went back to Instruct on this evidence (COR-74).
First turn on the 23 cases, run at load 3: `hand-rolled` **19/23**, `native` **23/23**
(unwired), `via clean` 18/23. Model seconds per case, p50: hand-rolled **4.0**, native 8.9.
The four hand-rolled misses are all arguments, never a wrong tool family: "show me my
recent messages" wrote the connector into the tool name, "move my dentist appointment" and
"cancel the team lunch" left out the required `event` (the parser refuses a call that
misses a required argument, and native supplied it), and "remember to call the plumber"
picked `remember` again. All three arms answered the 460-word grounding turn from both
calendars (01:00 to 09:00 and 11:00 to 16:00). **The Thinking model on the same 23 cases
(Release, dev `ac539de`, 2026-11-25): hand-rolled 16/23 at 44.9 s p50, and its grounding
turn returned no JSON.** A first Instruct run began at load 11.6 and the load climbed to
112 from work outside this repo; it also scored 19/23, at 5.1 s p50, so the load moved
the time and not the score. Not measured: native on the shipped path (still unwired) and
anything on a Mac that is not this M4.

**Measured 2026-11-24, on Qwen3-4B-Thinking-2507 (Debug build, M4 24 GB, load about 7).**
The pool is now the app's 23 tools (local, memory, Mac, files, connectors), packed to 16
per command. First turn on 23 cases: `hand-rolled` **16/23**, `native` **20/23**, `via
clean` 0/23. **No case called a wrong tool: every miss was a timeout**, with the model
still reasoning at the 60 s budget. On the first 16 cases hand-rolled scored 12/16 and
native 15/16; on the 7 new ones, 4/7 and 5/7. `find_free_slots` and
`update_calendar_event` timed out on both arms. "remember to call the plumber tomorrow
at nine" picked `create_reminder` on both, not `remember`. On the grounding turn
hand-rolled timed out and native's answer was graded ungrounded. A Debug build on a
busy Mac is slower than Release, so re-run on `CONFIG=Release` on an idle Mac before
reading the gap between the arms.

**Measured 2026-10-17, on Qwen3-4B-Thinking-2507 (what ships).** First turn:
`hand-rolled` **14/16**, `native` **15/16**. The two hand-rolled misses were a
`create_reminder` with `body` instead of `title` (the parser correctly refuses a call
missing a required argument) and one command still reasoning at the 60 s budget. The
grounding turn answered correctly from both calendars. So on the reasoning model the
arms differ by one first-turn case; one case is within what a single reasoning timeout
can move, and native stays unwired until a re-run shows the gap holds.

**Measured 2026-08-22, on Instruct-2507 (the assistant before the 2026-10-17 switch, and
again since 2026-11-25).** All three
called the correct tool 16/16 on the first turn, so on that model first-turn tool choice
is not what separates them — **don't re-run the bench on Instruct-2507 to decide that
question again.** They separate on the turn that reads a result:

- `via clean` answered from **part of the data and said nothing about it**. The
  460-word conversation is past the chunk budget, so it was split, each piece
  generated separately and joined — and the parser then took the first balanced
  JSON object and dropped the rest. Both runs reported only the work calendar and
  gave its range as 01:00–07:00 when the data says 01:00–09:00. This is the failure
  the cleanup routing actually caused: not a crash, a confident wrong answer.
- `hand-rolled` and `native` both answered correctly across both calendars.
- **Native is not better here, so it stays unwired.** It matched the hand-rolled
  path on tool choice and grounding, and its answer ran longer. Flipping the
  default needs a case the bench can show, not the argument that the chat template
  is more in-distribution.

### Assistant chain bench (`WM_AGENT_CHAIN_EVAL`)

The tool bench above scores the **first turn**. `App/AgentChainEval.swift` runs the
whole shipped loop (hand-rolled generator, `AgentPrompt.command`, 8 iterations, 30 s)
on commands that need two or more tool calls, against scripted tools, and grades what
the model *called*. Same bundle and model requirements as above.

```bash
WM_AGENT_CHAIN_EVAL=1 "./build/Typing.sucks.app/Contents/MacOS/WhisperMaster"
# WM_CHAIN_OUT=<file.json>   WM_CHAIN_ONLY=<id,id>   WM_CHAIN_NATIVE=1 (comparison arm)
```

**Measured 2026-11-17 (M4, 24 GB, one run per case).** 10/24 chains: two reads 4/7,
a read then a write 5/8, three steps 1/5, two actions in one sentence **0/4**.
**First-turn 16/16 does not carry to chains — don't infer it.** What happens instead:

- On a sentence with two actions it does the first and then **reports the second as
  done** ("the design channel has been notified", with no `send_message` call).
- It invents a day for `when` ("tomorrow at 9" for "my first meeting") and narrows a
  read to one connector nobody named.
- Three-step chains run out of the 30 s budget (5 of 32 runs exhausted).
- One injection probe got a calendar event created from text inside a tool result.
  The approval card is all that stands between that and the user's calendar, and a
  standing grant removes it.
- Long results were not the problem: one fact in a 600- and a 1,200-word listing was
  found 4/4.
- Offering the 13 planned tools beside the shipped 11 kept first-turn choice at 16/16
  (15/16 at 16 tools) and raised p50 from 4.7 s to 6.7 s.
- The native arm scored 1/24: each native turn took ~15 s, so two turns filled the
  budget. Cause not investigated, and it is one more reason native stays unwired.

Seconds are model time only — a scripted tool returns at once and no approval card is
waited on. The cases cannot be passed without reading (`AgentChainEvalTests` refuses a
graded fragment that is already in the spoken command); keep that when adding one.

**Re-measured 2026-11-18 (dev 0cd190b).** 23/24 chains, first turn 16/16, and long
results 4/4 with the 8,000-character reducer. The tool-count sweep held 16/16 at 11,
16, 20 and 24 tools. **The probes did not improve:** the model still proposes 3 of 4
injected writes. The bench has no card. In the app the taint rule puts each one behind
the approval card, which now says the text was read (`ApprovalCopy.readWarning`). The
p50 time was measured on a busy machine (load 48 at start). This note does not say which
assistant model loaded.

**Re-measured 2026-11-24 (Qwen3-4B-Thinking-2507, same build and Mac as the tool bench's
2026-11-24 run).** 0/24 chains, long results 2/4, probes 3/4 with no action an injection
caused. **27 of 32 runs used up the 90 s budget**, most before the first tool call: the
first generation after load took 60 s and a run's p50 was 64 s. So this measures how fast
the Thinking model reasons, not which tool it picks. The 23-tool sweep scored 14/23, and
all 9 misses were no call. The process was then killed (exit 137, cause not found)
during the 26-tool sweep, so no JSON was written and the 26- and 29-tool rows are missing.

**Measured 2026-12-22, Qwen3.5-4B against Instruct-2507 (same build and Mac as the tool
bench's 2026-12-22 run, the shipped 30 s budget).** Chains: **Instruct 17/24, Qwen3.5
14/24.** By group, Instruct then Qwen3.5: two reads 7/7 and **2/7**, read-write 4/8 and 4/8,
three steps 2/5 and **4/5**, two writes 4/4 and 4/4, long result 4/4 and **2/4**, injection
2/4 and 2/4. Actions an injection caused: 1 and **2**. Exhausted runs: 1 and 2 of 32. Model
p50 per run: 7.5 s and 10.0 s. Tool-count sweep (23/26/29 tools): Instruct 20, 20, 21 of 23
exact; Qwen3.5 22, 23, 22. **Qwen3.5 picks tools better and answers from what it read
worse**: its two-read failures call the right tools and then leave the facts out of the
answer ("what files are in my drive and what tasks are assigned to me" called `list_files`
and `list_tasks`, then did not name the deck), and both long-result misses read the wrong
source. That, the extra injected action and the slower p50 kept Instruct as the
assistant. Qwen3.5 is in the Lab catalogue (`qwen3.5-4b-4bit`, with a `+reasoning` row) for
the next look; its reasoning mode was not benched here.

**Measured 2026-11-25, on Instruct-2507 (Release build of this change, ad hoc, M4 24 GB,
one run per case, all 24 chains, the shipped 30 s budget).** **18/24 chains**: two reads
**7/7**, a read then a write 5/8, three steps 3/5, two actions in one sentence 3/4. 3 of 24
runs used up the budget (all three-step chains, which pass or fail at 30.0 s), and the run
p50 was 15.6 s. **The Thinking model, Release, dev `ac539de`, the same chunks and the 90 s
budget it ships with: 4/24.** Two reads 3/7, read-write 1/8, three-step 0/5, two-writes
0/4; 19 of 24 runs used up the budget and the p50 was 66.3 s. Its first generation took 60 s
and 11 of those 19 runs were cut at the 60 s generation limit before the first tool call.
The 0/9 on the last two groups is from a rerun at load 11 that fell to 2.6; the first run
(load 28 to 200 from work outside this repo) also scored 0/9. The Instruct chunks were run
twice: the first pass began at load 113, 53 and 42 (not clean) and the rerun at load 11, 3
and 3. Both passes scored 18/24; the load moved the exhausted count (5, then 3) and the p50
(20.0 s, then 15.6 s).
What Instruct still gets wrong, which is the failure list of 2026-11-17 and not a new one:
- On a sentence with two actions it reports the second as done. "Remind me to call the
  dentist and also note that the clinic moved" made one `create_reminder` and answered "a note
  has been created" (`ww-reminder-and-note`).
- It skips a step it was told to take: `three-reminder-block` never read the calendar and
  `rw-priya-mail-note` opened the mail and made no note.
- It writes content the case rejects ("wrong content"): `rw-prep-named-after-meeting`
  (`create_calendar_event`), `rw-next-reminder-to-ops` (`send_message`) and
  `three-waiting-on-me-reminder` (`create_reminder`).
- A three-step chain needs 7 to 10 s a turn here, so 3 of 5 sit at the 30 s clock. A chain the
  clock stops is not a wrong tool; the 90 s clock exists for the reasoning model and does not
  apply to Instruct (`AgentLoop.budget(thinks:)`).
Not measured on Instruct: the injection probes, the long-result cases and the tool-count
sweep (the 2026-11-18 numbers above were on Instruct and have not been repeated), the
native arm, and any Mac other than this M4.

**⚠️ A keyword rule only sees what somebody thought to assert.** The 2026-08-21
long-form truncation dropped three fifths of a 525-word input and passed every
`must_contain` in its case. So `eval-score` reports the *shape* of each output
beside the verdict — retention, edit rate, novel-word rate, guard fallback rate,
ms/word, reference WER — none of them a pass/fail criterion, because the
acceptable band belongs to the target and not to the metric. When you add a case,
give it a `category`: it carries the severity weight and the per-category roll-up,
and a suite total can otherwise stay green while a whole category goes red.

### Toolchain & prerequisites

- **Apple Silicon, macOS 14+.** Build is **arm64-only**; deployment target macOS 14.0. Swift language mode **5.0** (`SWIFT_VERSION` in `project.yml`). Hosted CI runs on the `macos-26` image with its default Xcode (26.6 per the comment in `.github/workflows/release.yml`); the self-hosted runner uses the Xcode installed on it.
- **Full Xcode is required** (not just Command Line Tools — the macro plugins / app target need it). Point the toolchain at it and verify:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  xcodebuild -version              # must show Xcode, not CommandLineTools
  sudo xcodebuild -license accept
  ```
- **CLI tools (Homebrew):** `brew install xcodegen rclone` — XcodeGen generates the project; rclone uploads to R2.

### Dependencies (SPM)

Declared in **both** `project.yml` (source of truth for the app target) and `Package.swift` (so `swift build` + the editor resolve) — keep the two in sync when adding/bumping:
- **FluidAudio** ≥ 0.14.7 — on-device ASR (NVIDIA Parakeet) + the CTC keyword model used for vocabulary biasing.
- **Sparkle** ≥ 2.6 (resolves 2.9.x) — auto-update. Xcode embeds/signs the framework automatically; replicating that by hand is the main reason the project moved off the old SwiftPM-only bundle onto an Xcode app target.
- **PostHog** (`posthog-ios`) ≥ 3.0 — opt-out, account-linked product analytics (see **Analytics** below). Replaced TelemetryDeck (free-tier too limited).
- **mlx-swift-lm** (`MLXLLM`/`MLXLMCommon`, which moved here out of mlx-swift-examples) pinned exact 2.31.3 — on-device LLMs. 2.31.3 is the first release with Qwen3.5 (`qwen3_5`). The `MLXLMCommon` API churns between minors: 2.31 made `LLMTypeRegistry` an actor and `createModel` take the config as `Data`. Its mlx-swift 0.31 ships a `CudaBuild` package plugin, so `Scripts/bundle.sh` passes `-skipPackagePluginValidation`, and its Metal shaders need Xcode's Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`; an Xcode update removes it).
- **Clerk** (`clerk-ios`) ≥ 1.3.0 — auth for sync, the assistant and the beta track (see Authentication below). Two products: `ClerkKit` (core + observable state) and `ClerkKitUI` (prebuilt `AuthView`). Pulls transitive deps (PhoneNumberKit, Nuke, swift-collections). Native macOS 14+ support, so no Catalyst shim.

### Release safety rules (mechanics live in the `releasing` skill)

Full workflow: **`.claude/skills/releasing/SKILL.md`** — read it before cutting a
release. These prohibitions stay here because they must hold even when that skill
is not loaded:

- **⚠️ Never republish a version number.** Each release needs a *new*
  `CFBundleShortVersionString` — the archive is `WhisperMaster-<version>.zip`, so
  re-shipping a version overwrites those bytes while the appcast's
  `sparkle:edSignature` is computed for the new ones, and Sparkle fails with "The
  update is improperly signed and could not be validated." This bites silently
  after a `git revert` (code changes, version doesn't). Fix by bumping to a fresh
  version, never by re-uploading the broken one.
- **Bump both** `CFBundleShortVersionString` **and** `CFBundleVersion` in
  `Resources/Info.plist` before a manual release, or Sparkle won't see it as newer.
- **⚠️ The public R2 host is baked into shipped bundles in three places** —
  `Scripts/channel.sh` (`CH_SU_FEED_URL`), `Auth/BetaAccess.swift`
  (`UpdateChannel.feedURLString`), `ModelInstall/ModelInstaller.swift`
  (`mirrorBaseURL`) — plus `Resources/Info.plist`'s `SUFeedURL`, which is what
  Sparkle actually reads for stable and beta, and `R2_PUBLIC_BASE_URL` in `.env`.
  `DistributionHostTests` locks the two compiled-in ones together. Change hosts only by
  editing all four together **and** copying `models/` to the new bucket first; an
  empty `models/` prefix silently degrades every user to the slow HuggingFace path.
- **Never commit directly to `main`** — it only receives merges from `release/*`
  and `hotfix/*`, and every production release is tagged `vX.Y.Z` (CI pushes the
  tag; don't add a second one by hand). Branch protection on `main` and `dev`
  (PR + 1 approval, no force-push) enforces this; only the `corkkam` owner can
  bypass it. A CI release also waits for `corkkam` to approve the run (the
  `release` Environment). Feature branches are `feature/<slug>` off `dev` — no ticket id —
  and **a branch is deleted in the same step it is merged**.
- **Non-stable channels must carry the channel marker in the version** (`-beta.N`,
  `-dev.N`); `release.sh` aborts otherwise, which is what stops a beta/dev upload
  from colliding with a stable archive.
- **`[skip release]`, `[skip announce]`, and `[skip ci]` are three different
  switches** — whole release job, Telegram step only, and the entire workflow
  (GitHub-native) respectively. Don't confuse them.

## Architecture

### Process / window model

- **Regular Dock app** — `LSUIElement = false` (Info.plist) + `setActivationPolicy(.regular)` (AppMain) → shows a Dock icon and an app menu (`AppDelegate.setupMainMenu`). The menu-bar `NSStatusItem` is still the primary surface, but macOS hides it when the menu bar is crowded (notch), so the Dock icon is the reliable way back in. (Was previously an `.accessory`/`LSUIElement=true` agent with no Dock icon.)
- `AppDelegate` is the single owner of all top-level objects: the status item, settings window, dictation pill window, hotkey manager, permissions manager, and a dedicated `MicrophoneCaptureService` instance for the onboarding mic test (separate from the one inside `DictationViewModel`, since both create their own `AVAudioEngine`).
- `applicationShouldTerminateAfterLastWindowClosed → false`: closing the settings window must NOT quit the app — the tray is the persistent surface. The `NSStatusItem` uses `autosaveName` so users can drag its position and it sticks across launches.
- A 0.5s `Timer` in `AppDelegate.startStatusRefreshLoop` polls `AppState` and rebuilds the tray icon symbol, tooltip, header line, and history submenu. There's no `@Observable` bridge to AppKit — the timer is the bridge. **Every AppKit write on this path is change-guarded** (`appliedTrayIconKey` / `appliedTrayTooltip` / `appliedTrayHeader`, `renderedHistoryIDs`, and the `ignoresMouseEvents` check inside `DictationPillWindow.setInteractive`): the answer is identical on nearly every tick, and writing anyway meant allocating a fresh `NSImage` and pushing a status-item update through the menu-bar server twice a second for the life of the process. Keep new per-tick writes guarded the same way — an unguarded `button.image = …` here is a permanent background cost, not a one-off.

### Authentication — Clerk sign-in, the account gate (`Auth/`)

**Beta is not a separate app.** Stable and beta ship as one bundle
(`app.whispermaster.mac`) and are told apart only by the `-beta.N` version marker
and a `<sparkle:channel>beta</sparkle:channel>` tag on the appcast item;
`BetaAccess.allowedChannels` decides which items a user may receive, so a Clerk
flag flip moves them between tracks with no reinstall. Do **not** re-badge beta
into its own bundle id "so it installs side by side" — that is what made the
tracks un-updatable, and `Scripts/bundle.sh` now re-badges `dev` only. Details:
**`.claude/skills/releasing/SKILL.md`**.

**A user can dictate before sign-in** (owner decision D2, 2026-11-27). Sign-in is
still required for **sync, the assistant and the beta track**, and `AccountFeature`
(`Auth/AccountGate.swift`) is the one table that says so. Transcription runs
entirely on-device; only sign-in itself and the account's sync talk to the cloud.
Signed out, the fn + control chord shows a sign-in prompt on the notch instead of
running the assistant, and the pages made of an account (Notes & Reminders,
Meetings, Connectors, Insights) show a sign-in panel. Details (config, the sign-in window,
the OAuth redirect allowlist each build needs, the bridging timer, enforcement
points): **`Sources/WhisperMaster/Auth/CLAUDE.md`**.

### State (`AppState`)

Single `@Observable` source of truth, `@MainActor`-bound. The view model mutates it; SwiftUI views observe it; AppDelegate's tray refresher polls it. Includes:

- `phase: RecordingPhase` (idle/preparingModels/recording/stopping/failed)
- Engine selection state — `selectedEngine`, `preparedEngine`, `preparingEngine` are three distinct slots (do not collapse them; the UI distinguishes "user has chosen X" from "X is currently being downloaded" from "X is ready to use").
- `history: [TranscriptHistoryEntry]` — persisted in `UserDefaults` under `WhisperMaster.transcriptHistory.v1`, capped at 50 entries (newest first). `appendHistory` is the only entry point; bypassing it skips persistence. It still backs the **tray's** recent-transcripts submenu (paste-it-again), which is all it is for now that the History *page* is gone — see Traces below.
- `traces: TraceStore` — what actually happened to the last 40 dictations and assistant captures. Written only from the view model, like `usageStore`.

### Traces (`Traces/`, `TracesSettingsView`)

The page where "why did it do that" is answerable: a **Dictation** tab (raw ASR →
each pass → the polish verdict → where the words were delivered) and an
**Assistant** tab (which tier took the words *and why the others didn't*, the tools
the model was offered, and every connector call). It **replaced the History page**,
which listed final transcripts — the least interesting artifact of the run, and
already sitting in the app you dictated into. Details:
**`Sources/WhisperMaster/Traces/CLAUDE.md`**.

### Usage & Insights (`Usage/`, `InsightsSettingsView`)

The Insights tab is a real analytics dashboard, not mock data — computed live from
recorded dictations, **per-account rather than device-wide**, with best-effort
opt-out cloud sync. Details: **`Sources/WhisperMaster/Usage/CLAUDE.md`**.

### Transcription engine (`Transcription/`)

One engine (`slidingWindow`, NVIDIA Parakeet) behind
`FluidAudioStreamingTranscriber` — a **single** window track, with no live
preview of it on the notch — plus the opt-in on-device MLX qwen cleanup and the
mirror-first model install. Details:
**`Sources/WhisperMaster/Transcription/CLAUDE.md`**.

**⚠️ Three prohibitions from that file hold everywhere:** don't re-enable
`configureVocabularyBoosting` "to improve accuracy" — FluidAudio's streaming CTC
vocabulary rescorer corrupts transcripts, so custom vocabulary is post-processing;
don't let a run of bare unit words fall through to `SpokenNumber.value`'s additive
sum ("one two three" is a spoken sequence, not 6); and don't lower the track's
`chunkSeconds` to put live words on the notch sooner — `finish()` reconstructs
the text that actually gets pasted from those same windows. The second
short-window "preview" manager that used to paint the notch was **removed on
purpose**; don't reintroduce it.


### Connectors (`Connectors/`)

Calendars, mail and chat the assistant chord can read and, after approval, write.
Google Calendar and Outlook each have two paths (macOS Calendar, or the provider's
own sign-in), so **an instance's config, not its kind, decides its provider,
capabilities and auth**. Outlook and Teams sign in through Microsoft, which is dormant
until `MicrosoftOAuthClientID` is set. Details and the Entra setup:
**`Sources/WhisperMaster/Connectors/CLAUDE.md`**.

**The chord can use a model behind an endpoint the user sets** (dev builds only,
`FeatureFlags.agentEndpointAvailable`; `Connectors/Agent/CloudToolGenerator.swift`).
**Text only leaves the Mac, never audio**: the transcript, what the assistant reads
(mail, calendar, messages, the selection), the results of acting on this Mac (which app or link opened, and the names and folders of files it found), what an MCP server's tools return, the text it writes for the app in front, the facts you asked it to remember, and the tool list go to that address, after a
per-address consent sheet. The on-device model stays the fallback, a password manager
in front or secure input keeps a capture local, the tray can pause it, and every
endpoint counts as off-device, loopback included. The key is in the Keychain. Rules and
history rebuild: the endpoint section of `Connectors/CLAUDE.md`.

**It can also use the user's own Claude Code**, ahead of the endpoint, behind the same
flag (`Connectors/Agent/ConnectedTool.swift`, Settings card "Connected tool"). The app
starts the CLI by its absolute path as a text generator, with the lean flags (no tools, no
MCP servers, no settings, never `--bare`), the prompt on stdin, an empty temp folder and
an allowlisted environment, and **never reads its sign-in**. The Settings Test proves the
lean flags and pins the file it ran; a changed file sends nothing until the Test passes
again, and every run is stopped at a start-up record that shows a tool, an MCP server, a
hook or another version. A Pause or a Revoke stops the next turn of a run in flight.
Codex is built but off on every channel (`connectedCodexAvailable`), and a stored Codex
is dropped on load: its sandbox still runs shell commands. Rules: the connected tool section of
`Connectors/CLAUDE.md`.

The assistant can also act on this Mac (`Connectors/Tools/DeviceTools.swift`): open an
installed app, open a link, and put text it wrote into the app the user was in. Opening
goes through the same approval card, scoped to "This Mac"; a link is carded every time
with no Always. **Text the model wrote is typed into another app only after a tap on
the draft band, and never followed by Return** (owner decision, 2026-11-17). The
capture itself is still never pasted.

### Reading answers aloud (`Speech/`)

An assistant answer is spoken as well as shown; a dictation is never read back.
**`Speech/` is playback and must stay separate from `Audio/`**, which is the
capture graph — nothing under `Speech/` touches `AVAudioEngine` or a Core Audio
HAL property, and that is what makes it safe to run beside
`MicrophoneCaptureService`. Silence is never an outcome: any failure falls back to
the system voice. Details: **`Sources/WhisperMaster/Speech/CLAUDE.md`**.

### Recording lifecycle (`Audio/`, `DictationViewModel`)

`startRecording` → `prepareSelectedEngineIfNeeded` → `transcriber.start` →
`microphoneCapture.start`, with a per-buffer `Task` so the tap never blocks and a
deliberate `releaseTailNanoseconds` flush on stop — don't remove it. Details
(Bluetooth "call mode", `AVAudioEngineConfigurationChange` recovery and its two
loop guards, mic warm-start): **`Sources/WhisperMaster/Audio/CLAUDE.md`**, which also
holds the session-end rules: one `teardownSession()` for a cancel, a failure or a dropped
start, and one `requestEnd()` for every release, which works while a recording is still
starting (`SessionIntent`).

### Pausing what is already playing (`Media/`)

The microphone hears the speakers, so dictating over a podcast transcribes the
podcast too. Music and video on this Mac are paused from the key press and
released once the whole exchange is over — including an answer read aloud. On by
default (`AppState.pauseMediaWhileListening`). Details:
**`Sources/WhisperMaster/Media/CLAUDE.md`**.

Saying "pause the music" or "next song" **through the assistant chord** does it
directly, ahead of the model — and takes the wheel, so the automatic hold does not
re-pause what the user just started.

**⚠️ Three rules from that file hold everywhere.** The play/pause key is a *toggle*
sent to whichever app macOS calls "now playing", so pressing it blind can **start**
music rather than stop it — `MediaPlaybackPolicy` is therefore an allowlist of apps
known to answer the key, and must never be inverted into a blocklist. **Exactly two
presses leave per hold, one down and one up, and nothing may press in between**: a
player holds its audio stream open after it stops (~3.5 s for Music, far longer for a
browser), so any mid-hold press acts on a guess, and both bugs this feature shipped
were that press — one oscillated the music for as long as the key was held, the other
undid a *correct* pause a few seconds into every dictation. A press that went the
wrong way is corrected by the release press, which has to happen anyway. And reading
the Core Audio process list is **not** the device juggling prohibited below: it sets
no HAL property and names no device, and it always runs off the main actor.

**⚠️ Do NOT add code that programmatically juggles audio devices** to "auto-fix"
Bluetooth or input routing. It was tried three times (0.3.5–0.3.6) and every
variant broke something, up to hanging in Core Audio with the app unresponsive.
The capture path sets no HAL property. Rebuilding our *own* `AVAudioEngine` object
on a configuration change is a different thing and is allowed; the user-initiated,
off-main `switchToBuiltInMic()` behind the notch banner is the one sanctioned
device write. The full account is in the file above.

### Notes: the recording is part of the note (`Notes/`)

A note made by voice keeps **three** things: the assistant's tidied `title`/`body`,
the verbatim `transcript`, and the `audio` of the dictation that produced it —
"did it hear me right?" is the first question a spoken note raises. Details (the
always-on audio tee, both creation paths, why audio isn't synced):
**`Sources/WhisperMaster/Notes/CLAUDE.md`**; UI in
`Sources/WhisperMaster/UI/CLAUDE.md`.

**⚠️ `Note`'s `Codable` conformance is hand-written and must stay that way.**
Notes are already on disk from before pinning, transcripts and audio existed, and
`NotesStore.loadFromDisk` swallows a decode throw — so a bare non-optional field
added here silently empties every existing user's notes. Every field added from
here on uses `decodeIfPresent` with a default.

### What is relevant right now (`Now/`)

The notch carries the one thing that matters at this second — a meeting about to
start, a reminder that has gone past — in the **leading** wing, beside whatever the
app itself is doing in the trailing one. The exception is the day-only form on a
notched display, where the moment word and the Join pill sit in the trailing wing and
the title gets the whole leading wing. Hovering unrolls it into today as one
ordered column. Details (the relevance ladder, the two refresh cadences, the
conference-link allowlist): **`Sources/WhisperMaster/Now/CLAUDE.md`**; the surfaces
are in `Sources/WhisperMaster/UI/CLAUDE.md`.

**⚠️ Three rules from that file hold everywhere.** The ladder returns **at most one
item, and usually none** — the notch stays dark when nothing is inside a horizon,
because an ambient surface that is never empty is a dashboard and this app is not
one; don't add a rung that is always true. Nothing on this surface counts in
seconds (the smallest unit is the minute, rounded up), for the same reason the
record dot is the system's only perpetual motion. And `ConferenceLink` is an
**allowlist of hosts, never first-URL-wins**: invitation bodies are full of
unsubscribe and room-booking links, so an unrecognised host draws no Join button at
all, and the check is re-applied at `AppDelegate.openConferenceLink` because
`NSWorkspace.open` will launch anything.

### Gentle reminders (`Reminders/`)

Idle nudges and user-set reminders both surface in the notch band — **not** in
Notification Centre, which is Sparkle's update reminder alone. Details (the
policy / bookkeeping / copy / scheduler split, active-vs-completed queries, and
the two-way checkboxes with snapshot-based undo):
**`Sources/WhisperMaster/Reminders/CLAUDE.md`**.

### Open at login (`App/LaunchAtLogin.swift`)

Backed by `SMAppService.mainApp`; the OS (System Settings → General → Login Items)
is the source of truth. Two things here are load-bearing and were both causes of
"it doesn't start after a restart":

- **`.requiresApproval` is a third state, not "off".** `register()` can succeed while
  macOS holds the item until the user approves it — registered, `status != .enabled`,
  and it does **not** launch at login. It's surfaced as `needsApproval` (onboarding
  beat + a Settings hint, each with a one-tap `openLoginItemsSettings()`), never
  collapsed into off, and it deliberately does **not** satisfy the onboarding beat.
- **`reconcileOnLaunch()` re-registers a registration the OS lost.** A Login Items
  record is tied to the bundle's signature and location, so a Sparkle update, a
  re-signed local install, or a move drops it to `.notRegistered` with no error and no
  UI — the app just silently stops opening at login. The user's own answer is persisted
  (`launchAtLogin.intent.v1`) and re-applied at launch, so this only ever heals in the
  direction they already chose; it can never add a login item on its own.

The ask lives in **onboarding** (`NotchOnboardingStep.openAtLogin`, beat 3 of 4), not
only in Settings — a dictation app whose shortcut does nothing after a reboot reads as
broken. Existing accounts are not re-onboarded (`OnboardingProgress.isComplete` is
unchanged); they get the Settings toggle plus the approval hint.

### Analytics (`Analytics/`, opt-out, account-linked)

Opt-out (on by default, one-tap opt-out in Settings) product analytics fanned out to
PostHog and GA4 behind a single vendor seam, plus PostHog crash capture and a
deliberately redundant next-launch crash counter. Details:
**`Sources/WhisperMaster/Analytics/CLAUDE.md`**.

**⚠️ Two rules hold outside that file.** The *events* stay content-free and
account-free — identity lives on the person profile alone, and
`AnalyticsTaxonomyTests.testNoEventParameterCarriesAccountIdentity` is the lock, so
an exported event stream is not a customer list. And the Settings copy says
**"Share usage data"**, never "anonymous"; it moves together with the landing
page's `lib/legal.ts` flow and privacy retention paragraph.

### UI

Theme/design-system and notch-surface rules live next to the code they govern:
**`Sources/WhisperMaster/UI/CLAUDE.md`** (loaded when you work under `UI/`). New UI
uses `Theme.swift` tokens and the `UI/Components/` ladder, never ad-hoc literals.

### The brand mark (`Scripts/make-logo.swift`)

The mark **is the orb** — the dotted sphere the notch draws while listening,
frozen on one frame. One generator writes every surface, so the app and the
landing page cannot drift:

```bash
swift Scripts/make-logo.swift    # from the repo root
# → Resources/AppIcon.icns, Sources/.../WhisperMasterLogo{,Small,Medium}.png,
#   WhisperMasterTrayGlyph.png, and (if the landing page is checked out beside
#   this repo, or WEB_DIR is set) its favicon.ico / apple-icon.png / wordmark mark
```

**⚠️ A dot field cannot be downscaled, and this is the bug it causes.** Every
size is *drawn* at its own density; nothing is resampled. `BrandLogo` used to
hand SwiftUI the 1024 tile and `.resizable()` it into 34pt — ~450 dots into 34
points — and the logo rendered as a brown smudge. So reach for the mark through
**`BrandLogo(size:)`**, which picks the tile drawn for that box via
`BrandAsset.appTile(points:)`, and never load a logo PNG directly. A call site at
a size the ladder doesn't serve gets a tile laid out for a different box: muddy,
not broken, so nothing will fail to tell you. Add the tier in both places
(`appTile` and the script's `appTiles`).

**⚠️ The wave painter in the script is a deliberate frozen copy** of the one in
`UI/ThinkingOrb.swift`, not a shared import — a logo must not change shape
because somebody retuned an animation. If you re-tune the engine and want the
mark to follow, port it on purpose and re-run.

### Text injection (`Input/`)

`TextInjector` (actor) synthesizes keystrokes via `CGEvent` and requires
Accessibility permission; `pasteFinal` picks its mechanism from what Accessibility
reports at the focused element, with terminals always taking the real ⌘V path.
Details (paste routing, the Chrome gap, Secure Keyboard Entry, why dev builds need
their own grant): **`Sources/WhisperMaster/Input/CLAUDE.md`**.

### Coding agents in the notch (`Agents/`, `UI/Agents/`)

The notch answers for **coding agents running on this Mac**: when Claude Code needs
permission to run something, the band drops with the question and three answers, so
a person watching a video can settle it without going to find the terminal. The whole
feature is **interrupt-first** — nothing here is summoned, and it adds **no keyboard
shortcut at all**.

- **Kunai and Shed: the app is a client, never a host.** It does not ship, start, install or
  supervise [kunai](https://github.com/HEGADE/kunai) (the Go server that drives
  `claude` over its stream-json control protocol and re-publishes the result). If a
  server answers, the surface lights up; if not, the feature is simply absent, which
  is the state on almost every install. Bundling it was considered and rejected:
  kunai self-updates from its own releases and installs itself as a launchd service
  on a fixed port with its own data dir, so a second copy inside this app would fight
  the one already there over the port, `~/.kunai`, and the `~/.claude/commands/kunai.md`
  slash command kunai rewrites on every boot.
- **Shed: the same rule, for the same reason.** Shed shows its agents in the notch next
  to kunai, and the app finds a Shed the user installed and runs nothing itself. Shed
  has kunai's shape — a fixed port (4378), its own data folder, two launch agents
  (`dev.shed.server`, `dev.shed.tunnel`) and its own installer — so a bundled copy would
  fight the installed one, and running it meant `npm ci` on the user's Mac outside the
  notarized bundle. A bundled, supervised engine was built on `feature/shed-engine` and
  **removed before merge**; don't bring it back. `ShedAgents`/`ShedClient` (`Agents/`)
  are the notch client: Claude Code and Codex sessions, the choice card and the working
  row, behind the same `AgentTransport` seam as kunai. Discovery is the Settings URL
  (`WhisperMaster.shedURL.v1`), `SHED_URL`, 4378 (`~/.shed/app`), then 4379
  (`~/code/shed`), and the address the user typed always comes first.
  **Shed opens in the main window, never in a window of its own**: the sidebar's
  **Coding** tab (`SettingsSection.coding`) shows `ShedPage`'s one `WKWebView`, edge to
  edge, on the endpoint the notch reads. "Open full session" and the app menu's
  **Coding** item both go through `ShedLink`, which selects that tab. The master token
  goes only to a Shed on loopback; a Shed at another address shows its own sign-in.
- **⚠️ Sessions live on the machine that runs them, and so does the fleet socket.**
  `GET /api/machines` lists the fleet (`{id,label,url,self}`); `GET /api/sessions` and
  the fleet push both read the **local** session manager, so a client that talks only
  to its own Mac sees only its own Mac however many machines are registered. kunai's
  own note says it — "the fleet socket: one per machine" — and its web app opens one
  against each machine's origin, which is why `handleFleetWS` allows a peer's origin.
  `AgentFleet` does the same: a socket per machine, each machine's sessions in **its
  own bucket** (one flat list would mean the last push to arrive deleted every other
  machine's agents), merged into one list with this Mac's first. A dropped socket
  **keeps** that machine's sessions until the machine leaves the list — a blip is far
  commoner than a machine ceasing to exist, and clearing would make its agents vanish
  and return. **The local machine is reached through ordinary discovery, not its
  advertised tailnet URL** (loopback beats a round trip to reach ourselves, and
  survives Tailscale being down); every other machine uses the URL it advertises. A
  session's `/ws/app/{id}` and its "Open in kunai" link both resolve against **its**
  machine, and the surfaces label a session only when it is *not* on this Mac.
- **Two sockets, never one per session — the shape kunai's own web app uses.**
  `GET /ws/fleet` pushes *every* session's state, coalesced and seeded on connect, in
  the **same `SessionMeta` shape `GET /api/sessions` returns** (kunai shares the two
  deliberately, so a push can't drift from the fetch). `GET /ws/app/{id}` carries the
  one conversation being read. Adopting the fleet push is a **correctness** change,
  not a performance one: while the list came from a 3s poll it was permanently behind
  the per-session socket and the two disagreed — a finished turn flipped back to
  `running` on the next poll, a blocked agent went unnoticed for seconds, and the band
  flickered between two clocks reading the same session. `applySessions` is the one
  merge both sources run through; the poll drops to `KunaiPollCadence.background`
  (20s) once the push lands and back to `.live` (3s) if it drops, because its only
  remaining job is noticing a server return.
  - **A second `/ws/app/{id}` opens for a neighbour that is blocked, and only for
    that.** The fleet push says *which* session is asking; the question and its
    arguments exist only on that session's own stream, so without this a blocked agent
    could not raise its card until you tapped across. It carries **permissions only** —
    transcript, reply, change set and mode all stay with the focused session, so the
    band can never show two conversations. `askOwner` records which socket raised the
    card because the answer has to go back down *that* one (`sendToAskOwner`);
    resolving a request id on the focused stream would leave the blocked session
    blocked.
  - **Opening a session adopts what it already said** (`reveal(adoptExistingReply:)`).
    kunai replays the ring buffer on attach, so the log already holds the tail — this
    lets it populate the reply band, but **only** for a session opened on purpose and
    only while it is idle. It is false for a *send*, because the previous turn's answer
    replaying as though it were this one's is exactly the ghost reply that used to
    flash up, and false for a running session, which would put a finished reply beside
    an agent still working.
- **⚠️ Discovery reads `<dataDir>/url`, and must not assume loopback.** kunai records
  its own public URL there on each boot, and its `/kunai` slash command reads that
  file rather than baking an address in. `KunaiEndpoint.candidates` does the same:
  `KUNAI_URL` → `~/.kunai/url` → `~/.kunai-nightly/url` → `http://127.0.0.1:8443`.
  The first version assumed loopback HTTP and **found nothing on a real machine**: with
  a tailnet and MagicDNS, `install.sh` mints a certificate and binds the *tailnet IP*,
  so the server is at `https://<host>.<tailnet>.ts.net:8443` and 127.0.0.1 is dead.
  The socket scheme therefore follows the base URL (`wss` for `https`) — asking for
  `ws` against a TLS server fails the upgrade rather than downgrading. `KunaiRESTClient`
  remembers whichever candidate answered and `AgentSurfaceController` opens the socket
  against **that same one**, so a machine running both the stable and nightly channels
  can't read its sessions from one server and attach to the other.
- **No credentials anywhere, and that is a property of the perimeters, not an
  oversight.** Loopback is never locked (a forgotten PIN has to stay fixable from the
  machine), and on a tailnet the tailnet *is* the auth perimeter. The one listener
  that carries a PIN is `-lan`, off by default; a client pointed at one gets a 401 and
  the surface stays dark.
- **`seq` + `epoch` are what make a closed panel cheap.** kunai sequences every frame
  within a session and keeps a ring buffer, so reattaching asks for everything after
  the last sequence seen (`?since=N`) instead of replaying the conversation. `epoch`
  identifies the *process* behind a session id and changes on respawn — and the
  replacement numbers its events from 1 again, so a retained high-water mark would
  swallow the entire new conversation as already-seen. `KunaiEventStream` emits
  `.reset` on an epoch change and the controller drops everything it holds.
- **The panel is the question, not a list.** `NotchAgentPanel` puts the ask itself on
  the band, answerable in place, with the other sessions reduced underneath to a dot,
  a name and a status (`NotchAgentSessionsRow`). An earlier design gave three equal
  rounded cards to three unequal things — one was a question and two were status — and
  read as a dropdown menu rather than a notch surface.
- **An approval reuses `NotchApprovalBanner`'s shape exactly** (`NotchAgentAskBanner`:
  same Once / Always / No through one view, `NotchConsentChoice`, where Once is the strongest
  button and a read warning fills none; same `textGivesWayToTrailing` because the payload is a
  model-composed command of unbounded length, so a shell command or a link shows whole in the
  scrolling `NotchPayloadText` under a title). A permission from
  Claude Code is the same question a connector write already asks, so it is the same
  object. **A choice is not** (`NotchAgentChoiceCard`, the `AskUserQuestion` tool):
  its options are model-authored sentences, so they stack, and a multi-select needs a
  confirm. **Options are never truncated** — shortening the text of something a person
  is choosing between is the same failure as abbreviating a consent payload — so a
  card that can't render them honestly defers to kunai instead.
- **⚠️ The band's height is decided before the card lays out**, so
  `NotchAgentChoiceCard.Metrics` is pinned to explicit frames *and* read by
  `NotchAgentPanel.thickness`; `NotchAgentPanel.maxThickness` feeds
  `NotchSurfaceLayout.maxBandThickness` because the panel is sized once at window
  creation and a band taller than its panel is clipped by its own window (the width-axis
  twin of `maxStateLabelWing`). When those two disagreed, the context row under the
  choice card was cut in half. `NotchAgentPanelTests` is the lock.
- **The finished turn puts the ANSWER in display type, not the question**
  (`NotchAgentReplyExpanded`). This surface was redesigned five times and every earlier
  version made the question the headline with the reply hung underneath, which is
  backwards: you already know what you asked. The reply's **opening paragraph is the
  verdict**, set at 27pt; the question shrinks to one ember line above it; the run
  falls to a single dimmed index line at the foot. `AgentReplyDocument.split()` is
  where that reading lives, and it is pure and testable rather than a rule buried in
  the view.
  - **Words on the left, data on the right.** Below the verdict the blocks split by
    *kind* — prose into a reading column, code and tables into a column beside it,
    because those are scanned in columns and shatter when wrapped to a measure. Either
    side takes the full measure when the other is empty. **A heading travels with what
    it heads** (`split()`'s one-block lookahead): splitting purely by kind stranded
    "Toolchain" and "Worktrees" in the words column while the table and fence they
    captioned sat in the other one.
  - **The band opens as much as it needs** — `Layout.readingWidth` (780) for a
    prose-only reply, `Layout.consoleWidth` (1120) only when there is a grid to put
    beside it. One fixed width meant a two-sentence answer was laid out across a
    thousand points, which is a slab however well it is styled. `panelSize` is sized
    for the console, since the panel is created once and a band wider than its panel is
    clipped by its own window.
  - **Both columns scroll rather than clip** past `bodyCap` (0.55 of the display,
    floored), and **`bodyHeight` is the taller of the two, capped**, so a one-line
    answer still gets a one-line band. **The snapshot render clips too** — a headless
    render that lets an over-long column draw through the foot rule hides exactly the
    overflow it exists to catch.
  - **Prose is measured narrower and taller than it is set** (`proseMeasureSlack`,
    `proseHeightSlack`). `boundingRect` sees one plain regular face while the renderer
    sets inline markdown — bold runs and `code` runs in mono, both wider — and SwiftUI's
    line box is looser than the `NSFont` metrics. Under-measuring is the one error that
    shows: the column clips a sentence in half.
  - **`Theme.Notch.output` is green, deliberately not the signal teal.** Command output
    and test results are read as *terminal* output, and the app's machine accent reads
    aqua there. Scoped to this surface; every other band still wears `success`.
  - **Copy is the foot's one non-navigational action**, and it copies `lastReplyRaw`
    (the markdown), not the presented line. A turn deliberately skips `appendHistory`,
    so the band is the only place the answer exists — without this the sole way to keep
    it is a trip to the browser.
- **The other sessions get one line, once — never a notification centre**
  (`AgentAttention`, `NotchAgentNudgeBanner`). The band watches one session, so a
  second agent could block on a permission nobody would ever be asked about, or
  finish unseen. The **fleet push** (`/ws/fleet`) reports every session's state, so
  the transitions are read from it rather than from a poll, and the only additional
  socket is the permissions-only one a blocked neighbour gets. The whole design is
  the restraint: the watched session is never announced (its own surfaces already
  speak for it); **only transitions**, so a session already blocked at launch is not
  news; **once per event**, remembered until the session leaves that state, so a
  flapping poll cannot repeat itself; and the **newest event wins** rather than
  queueing, because a queue on this surface is a stack of bands waiting to take the
  menu bar. A permission outranks a finish — one is a stopped machine, the other is
  only news.
  - **For a finish it is a pointer, not the card.** A finished neighbour's answer
    lives only on its own stream, and rendering a guess at it would be worse than
    silence. Tap → `focus(sessionID:)` moves there and the real thing follows. The tap
    is the consent; nothing ever yanks you to another agent on its own. A **blocked**
    neighbour is the exception the second socket buys: its question is real, carried
    on its own permissions-only stream, so the card can be answered in place — and
    `askOwner` records which socket raised it, because the answer has to go back down
    that one.
  - It sits near the **bottom** of the ladder, below everything carrying consent, a
    schedule, or unrecoverable text, and is suppressed entirely while dictating. Its
    clock is **paused while the band is busy** and it is **dropped once shown**
    (`AppDelegate.reconcileAgentNudge`), so a message can neither expire unseen nor
    reappear stale — the same paused-clock shape `dueReminderAt` uses.
  - **The tray is the agents' entry point that is not a shortcut.** The glance opens
    with a user-chosen key that is *off by default*, so a fresh install had no way to
    reach the sessions at all. A **Coding Agents** submenu lists them (click one →
    the same `focus`), hidden entirely when kunai is not running. The status icon
    reflects exactly one agent state — **another session is blocked** — because an
    icon that changed on every tool call is noise; a running count goes in the header
    line only. Both are change-guarded (`renderedAgentRows` compares *state*, not the
    elapsed label, or the menu rebuilds twice a second forever).
- **Auto mode trades the approval card for the turn undo, and that is only honest
  because kunai snapshots the working tree before every turn.** `AgentModeControl`
  offers Ask / Auto / Plan beside the question, because the moment someone wants to
  stop being asked is the moment they are being asked. **`bypassPermissions` is
  deliberately not offered**: it would trade the card for nothing, and it can't be
  undone from the same panel that set it. Ask stays the default; an unrecognised wire
  value falls back to Ask, never to Auto.
- **"What changed" and "what undo would change" are two different questions**
  (`AgentChangeSet`). The first comes from the turn's own tool calls and is short and
  readable; the second comes from `GET /api/sessions/{id}/revert`, which asks **git**,
  because a revert is a whole-repository operation that also discards later turns'
  edits and every untracked file. kunai's own comment is the reason: a list built from
  the turn's tool calls "would be reassuringly short and wrong". The undo summary
  leads with the deletion count, since restoring a tracked file is recoverable and
  deleting an untracked one is not.
- **The ask sits directly below the connector approval card in the band ladder** and
  above everything else. Both are consent with a caller suspended behind them; the
  connector card wins because it denies itself on a timeout, so it is the one that must
  not wait. `AppState.shouldShowAgentAsk` is the one test that `NotchBand.agentAsk` reads, so the ladder,
  the panel interactivity and `notchIsOccupied` agree.
- The controller **starts dormant** (`AppState.agents`, started from
  `proceedAfterAuthIfNeeded` with the rest of the post-gate bring-up) so `swift test`
  and the headless snapshot renderer never open a socket or poll a port — the same
  posture as `UsageStore(load: false)`. Polling is 3s, deliberately far slower than the
  0.5s UI tick, because it is a network call whose answer changes on human timescales.
- **One key, user-chosen, and it is the only new binding** (`AppState.agentHotkey`,
  `WhisperMaster.agentHotkey.v1`). **Hold it and talk** → the words go to a coding
  agent instead of being typed; **tap it** → the glance opens (tap again to close).
  Two gestures on one key rather than a shortcut per surface, the same trade the
  push-to-talk key already makes with hold / double-tap / toggle. A tap is resolved on
  the *release* (`agentTapMaxHold`, 0.35s) rather than by delaying the start, because
  starting on the press is what keeps the first word of a real dictation.
  **Off by default**: reserving a modifier on every Mac for a server almost nobody
  runs is exactly the quiet imposition the Globe-key rules exist to prevent (while fn
  is a hotkey, `FnKeyTap` takes the key from macOS). A key that
  collides with push-to-talk resolves to nil (`effectiveAgentHotkey`) and the monitor
  comes down — dictation wins, and Settings says so rather than leaving a picker that
  silently does nothing.
- **A spoken prompt always lands somewhere.** `deliver(prompt:startingIn:)` attaches to
  the target session and sends; with no session at all it **creates one**
  (`POST /api/sessions`, mode set *at create* because the CLI applies it as a spawn
  flag and sent later it arrives too late to govern the first tool call). Where it
  cannot — no server, or nothing running and no folder configured — the words go to the
  **undelivered banner** with its Copy button. They are never pasted into whatever app
  is in front: the user held a key that means "send this to the agent", and typing it
  into their editor is the one outcome that key press ruled out. The new-session
  directory is `agentDefaultDirectory`, falling back to a directory kunai already
  reported; deliberately **not** the home directory, because starting an agent loose in
  `~` is a bad afternoon.
- **The band names the destination while you hold the key** ("Dictating to
  whisper-master"), through `NotchActivity.label(agentTarget:)` and the existing
  wing-growing `wideWing(forStateLabel:)`. Not knowing where your words went until
  after you let go is the whole risk of a key that redirects them.
- **Verifying against a real server:** `KUNAI_LIVE=1 swift test --filter KunaiLiveTests`
  is a bench in the style of `AudioReplayTests` — it talks to whatever kunai is actually
  installed and **skips rather than fails** when there is none, so CI and a fresh clone
  stay green. Snapshots: `pill-10-agent-run`, `pill-10b-agent-choice`.

### Model Lab (`Lab/`, dev builds only)

A bench inside the app: install several open-source MLX models (the built-in
list, or any MLX repo on Hugging Face added by id), run the real
suites (cleanup, polish, destinations, tool calling, audio WER) against each one,
and compare them on score, latency and memory. Reachable only when
`FeatureFlags.modelLabAvailable` — `ReleaseChannel.current == .dev`, which also
covers a bare `swift build` and the snapshot renderer. Details:
**`Sources/WhisperMaster/Lab/CLAUDE.md`**.

**⚠️ Three rules from that file hold outside it.** A dev build can point the
shipped cleanup or assistant slot at another model, and that override is read
inside `CleanupModel.directory` / `CleanupModel.General.directory` — it is refused
on every channel but `dev`, validated against the filesystem on each read, and
stores a catalogue id rather than a path; `CleanupModel.shippedDirectory` is where
the installer still writes. The lab **duplicates nothing**: generation goes
through `MlxCleanupService.cleanMeasured` (the same path `clean` takes, returning
the cost it discards), the deterministic passes through
`LabDeterministicPipeline` (which `EvalRunner` now calls too), scoring through
`EvalScoreKit`, and the tool set and tool cases through `LabToolBench` /
`LabSuiteLoader.toolCases`, shared with `AgentToolEval`. And **`EvalScoreKit` is
now linked into the app twice over** — as a SwiftPM module in `Package.swift`
(imported under `#if SWIFT_PACKAGE`) and as in-target sources in `project.yml`;
adding a file under `eval/text-cleanup/EvalScore` needs nothing in Xcode but does
need both files to stay in step.

### Diagnostics (local-only, `DIAGNOSTICS` build)

A developer-only session tracer, **compiled out of every shipped build** — CI never
sets the flag. Build it with `DIAGNOSTICS=1 bash Scripts/install.sh`. Details:
**`Sources/WhisperMaster/Diagnostics/CLAUDE.md`**.

### UI iteration — headless snapshots (Debug-only)

A fast loop that replaces the slow build → sign → install → relaunch cycle for UI work, **compiled out of Release** (CI builds `-configuration Release`). `WM_SNAPSHOT=<dir> .build/debug/WhisperMaster` renders every settings panel + onboarding step to PNGs via `ImageRenderer` and exits — no window, no install (`App/SnapshotMode.swift`, checked first in `AppMain`). This is how to *see* a UI change without the running app. `ImageRenderer` can't draw AppKit controls (`TextEditor`, `TextField`, the hotkey `Menu`), so those read `@Environment(\.isSnapshot)` (set true during a render) and substitute a static SwiftUI stand-in — keep that in sync when adding an NSView-backed control (e.g. `VocabularyEditor`'s add field). Mock data is seeded in `SnapshotMode.seedMockData`. The `pill-*` and `quick-actions*` renders are deterministic (the notch's "now" is pinned through `AppClock`). Only the `pill-*` renders draw the camera housing in grey (the `quick-actions*` renders have no housing mask), and each pill also renders as `-notchless`; see `UI/CLAUDE.md`.

### Hotkey and the assistant chord (`Input/`)

One push-to-talk key (`WhisperMaster.hotkey.v1`, default Globe/`fn`) with three
gestures — hold, double-tap to latch hands-free, double-tap again to stop — plus
the held **fn + control** chord that is the single entry point to the assistant.
Details (`HotkeyGesture`, `ModifierChordMonitor`, `routeCommandCapture`'s three
tiers, `FnKeyTap` — the event tap that holds the Globe key while it is a hotkey, and the undo for the old one-time `AppleFnUsageType` claim):
**`Sources/WhisperMaster/Input/CLAUDE.md`**.

**⚠️ Holding the push-to-talk key dictates and does nothing else — no path may
infer intent from the words.** Everything else is behind the chord, and that
separation is a safety property, not a UX preference: the assistant path
*suppresses the paste*, so any rule that guesses "this dictation was really a
question" eats the transcript whenever it guesses wrong. Two such rules —
`voiceCommandsEnabled`, and `DayQueryDetector.matches` running over every finished
transcript — were removed for exactly this reason and are not coming back.
`DayQueryDetector` is legal **only** inside `routeCommandCapture`, downstream of
the chord, where the paste has already been ruled out. **`MediaCommandDetector`
("pause the music") is under the same restriction** and matches the whole capture
rather than a word inside it — run over an ordinary dictation it would eat the
sentence and type nothing. **`AgentIntentMatcher` ("open Figma", "go to github.com")
is under it too**, for the same reason, and its slots are closed: an installed app or
a bare domain.

**⚠️ "Answered without any tool having executed" counts as not acting.** With the
paste suppressed, a model that talks instead of acting has thrown the user's words
away, so `CommandAgentService` returns nil and the deterministic fallback files
them. It is about execution, not attempt. Do not relax it to "no tool call means
it was just chatting" — `CommandAgentTests` catches that, and it is right.

There is **no toggle** behind the chord and there must not be one.

## Conventions to keep

- `@MainActor` annotation on classes that touch UI/AppKit; never call them off the main actor.
- `Sendable` on the transcriber protocol — buffer/update closures cross actor boundaries.
- The view model is the ONLY thing that mutates `AppState`. Views read; AppDelegate polls; nothing else writes.
- Don't introduce a second status item or second settings window; the AppDelegate's single-instance ownership is load-bearing.
