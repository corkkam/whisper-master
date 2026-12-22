# Model Lab (`Sources/WhisperMaster/Lab/`)

Loaded when Claude works under this directory. The dev build's bench: install
several open-source MLX models, run the app's real suites against each one, and
compare them on quality, latency and memory.

### What it is for

One question — **is this candidate better than what ships** — and the page is
shaped around it. `Compare` (baseline against candidate, case by case, with the
words) is the default half; the ranked table is the other tab; the history rail
is the third piece, because a bench nobody can look back at cannot say whether
last month's change held.

### The gate, and why it is repeated

`FeatureFlags.modelLabAvailable` is `ReleaseChannel.current == .dev`, which also
covers a bare `swift build` run and the headless snapshot renderer. The page is
**absent** on other channels rather than "Coming soon" (`SettingsSection.isListed`):
it is not a roadmap entry, it is a bench for whoever is building the app.

**`LabModelOverride` repeats that gate, and that repetition is the load-bearing
one.** The UI being unreachable is a convenience; the model not loading is the
guarantee. It is fenced three ways: refused on any channel but `dev`, validated
against the filesystem on every read (a deleted model falls back to the shipped
one instead of wedging cleanup on a missing directory), and it stores a
**catalogue id**, never a path. It is read from `CleanupModel.directory` and
`CleanupModel.General.directory` — deliberately low, so the installer's
`isInstalled` check, the manager's retry loop and the Settings hint all get one
consistent answer to "which model is this". `CleanupModel.shippedDirectory` is
where the installer still writes.

### Nothing is duplicated, and that is deliberate

Every number the lab reports comes from the code that ships, not from a copy:

- **Generation** — `MlxCleanupService.cleanMeasured` / `generateWithToolsMeasured`
  are the same path `clean` / `generateWithTools` take, returning the
  `GenerationCost` the dictation path throws away. A bench that re-implemented
  generation to measure it would be measuring something else.
- **The deterministic passes** — `LabDeterministicPipeline.run` (in
  `LabBenchRunner.swift`), which `EvalRunner` now calls too. The ordering rule it
  encodes (collapse self-corrections *before* ITN) only holds while every copy
  agrees, and there were two copies.
- **Scoring** — `EvalScoreKit`'s `Scorer`, `EvalCase` and `WER`, the eval's own
  mechanical arbiter. SwiftPM builds it as a module (`Package.swift`) and the Lab
  sources import it under `#if SWIFT_PACKAGE`; the Xcode app target compiles the
  same files in-target (`project.yml` → `eval/text-cleanup/EvalScore`), where
  there is nothing to import. **Keep both in step when adding a file there.**
- **The tool set and the tool cases** — `LabToolBench` and
  `LabSuiteLoader.toolCases`, shared with `AgentToolEval`. Two benches drifting
  apart on which commands they ask about would make their numbers incomparable,
  which is the only reason to have two.
- **The guard** — the real `CleanupFaithfulnessGuard`, with the target's own
  `allowsRephrase`.

**The subjective quality call is still Claude Code's, outside the app.** The lab
scores keyword rules, WER and tool correctness, and exports a run in exactly the
`results.json` shape `eval-score` and the run-history dashboard already read
(`LabRunExport`), so nothing downstream had to change.

### The case files are found, not bundled

`LabPaths` resolves the checkout: `WM_LAB_REPO`, then a folder the user picked
(`WhisperMaster.lab.repoPath.v1`), then the repo this binary was compiled from
(`#filePath`). A candidate is only accepted when `cases.jsonl` is really in it, so
a wrong folder says so when it is chosen rather than at the start of a 15 minute
run. Bundling the suites would mean two versions of every case and a build step to
keep them equal; this is a dev surface on the machine that built it.

### Any Hugging Face model, by id

The catalogue is `LabCatalog.builtIn`; anything else is typed into the rail's
"Add from Hugging Face" field (a bare `owner/name` or a pasted URL) and saved in
`LabCustomModels` (`WhisperMaster.lab.customModels.v1`), with the id `hf:<repo
lowercased>` so it can never collide with a built-in one.

- **The repo is checked when it is added, not when the run starts.**
  `LabHuggingFace.check` reads `GET /api/models/<id>?blobs=true` and refuses a
  repo that is missing, gated, has no `config.json` / `tokenizer.json` /
  `.safetensors`, has no chat template, or names a `model_type` the pinned
  MLXLLM cannot build. It needs `tokenizer.json` specifically because the
  download fetches `*.json`, `*.safetensors` and `*.jinja`, never
  `tokenizer.model`.
- **⚠️ The chat template is often in `chat_template.jinja`, not in the API.**
  Every Qwen3 2507 build and SmolLM3 keep it there, so the API's `config`
  carries none. The check fetches that file, and `LabHuggingFace.download` adds
  `*.jinja` to the fetch because `MLXLMCommon.downloadModel` does not: a 2507
  model fetched by MLX alone arrives with no template and fails every prompt. Hugging Face answers **401, not 404**, for a repo
  that does not exist when you are not logged in.
- **Supported architectures are asked of `LLMTypeRegistry`, never copied.** The
  registry has no lookup, so `isSupportedModelType` builds from a config file that
  does not exist: an unknown type throws `unsupportedModelType` first. Bumping
  mlx-swift-lm widens the list with no edit here. The probe is `async` (the registry
  is an actor since 2.31) and builds from an empty config.
- **The tool suite is offered only when the chat template takes `tools`.**
  Same reason a normalizer is kept out of it.
- **A saved repo id is re-validated on every read.** It becomes a directory under
  the Hugging Face cache, and the slot override can point the shipped cleanup path
  at that directory, so `..` in a hand-edited defaults value must not become a path
  out of the cache. This is what keeps `LabModelOverride`'s "never a path" fence
  true for added models.
- **The runner downloads before it loads.** The load is capped at 60 s
  (`MlxCleanupService.loadTimeoutSeconds`), and a load that had to fetch first
  spent that minute on the network, so anything much over a gigabyte failed as
  "load failed" without reaching the GPU. This applied to the built-in candidates
  too. Progress goes to the run log every tenth (`LabDownloadTenths`).
- **⚠️ The first download after launch can be refused as "offline".** The hub
  client creates its network monitor on that call and reads "not connected"
  until `NWPathMonitor` reports. `LabHuggingFace.download` retries
  `offlineModeError` twice. The client also counts Low Data Mode and a phone
  hotspot as offline, which no retry fixes, and the error says so.
- **⚠️ Generation stops on the chat template's end-of-turn token, not only on
  `eos_token`.** Gemma ends a turn with `<end_of_turn>` and Phi-4-mini with
  `<|end|>`, while their `eos_token` is something else, so without
  `EndOfTurnTokens` both wrote invented follow-up turns, the guard rejected every
  output, and run 7 scored them as the no-op fallback. The markers are read from
  each model's own `tokenizer.json`. **Every load from disk takes the same
  configuration** (`MlxModelConfiguration.local`, through
  `MlxCleanupService.prepare(directory:)`): the lab, `EvalRunner`, and both shipped
  slots. While only the lab added the stops, a model could rank well here and then,
  pointed at the cleanup slot on a dev build, have every output rejected and do
  nothing. Do not build a `ModelConfiguration(directory:)` by hand.
- **Remove takes the files with it.** An added model off the list is a download
  nobody can reach from the page. Saved runs keep their results under its name.
- Live check of the API shape: `LAB_HF_LIVE=1 swift test --filter LabHuggingFaceTests`
  (skipped otherwise).

### Qwen3.5-4B (catalogue row `qwen3.5-4b-4bit`)

Needs mlx-swift-lm 2.31.3+ (`qwen3_5`). The MLX conversion is the vision-language build;
the LLM loader drops the vision weights. Its template is a hybrid (`enable_thinking`), so
it gets a `+reasoning` row, and the plain row can take the assistant slot through the
override. Measured against Instruct-2507 on 2026-12-22 (root `CLAUDE.md`, both bench
sections): better first-turn tool choice (23/23 against 19/23), worse chains (14/24
against 17/24), so it stays a candidate.

### Reasoning models

A model that thinks before it answers is benched on the **tool suite only**, as a
row of its own, so it can sit beside the shipped assistant in one run.

- **`LabReasoning` is read off the chat template.** `enable_thinking` anywhere →
  `.optional` (Qwen3 hybrids, SmolLM3). `<think>` opened after the *last*
  `add_generation_prompt` → `.always` (Qwen3 Thinking-2507, the R1 distills).
  Only the tail counts: the shipped Instruct-2507 template names `<think>` in its
  body to strip it from earlier turns, and is not a reasoning model.
- **A hybrid gets two rows over one download**: the plain row, and
  `<id>+reasoning` (`LabModel.reasoningVariant`, assistant-only, `thinks`). An
  `.always` model is one row, assistant-only, and an added one that also takes no
  tools is refused: no suite here could measure it.
- **The reasoning budget.** `generateWithToolsMeasured(thinking:)` renders with
  `enable_thinking: true` and gets `reasoningMaxTokens` (2048) and
  `reasoningTimeoutSeconds` (60 s). The lab passes `thinking` per row; the shipped
  assistant gets the same budget from the resident model (`loadedThinks`). The
  cleanup path still renders with `enable_thinking: false` on 512 tokens / 12 s,
  which would cut a reasoning model off before it answered.
- **A model out of budget with no `</think>` scores no answer, never its
  reasoning.** Its reasoning can name the tool it is weighing, and handing that to
  the parser would pass a model that never answered. The case says "still
  reasoning when the budget ran out".
- **⚠️ A reasoning row can never take a shipped slot.** `LabController.canUse`
  refuses it and `LabModelOverride.directory` repeats the refusal, because the
  shipped paths cannot reason and an `.always` model would time out on every turn
  of a dev build's assistant. Making the assistant reason is a change to
  `CommandAgentService`'s budget and prompt, not a lab toggle. **That change was
  made on 2026-10-17**: the shipped assistant became Qwen3-4B-Thinking-2507 and the
  assistant paths reason when the resident model does (`MlxCleanupService.loadedThinks`,
  recorded at load). **It was reversed on 2026-11-25** (COR-74): the shipped assistant
  (the `.shippingAssistant` row) is Qwen3-4B-Instruct-2507 again, and the Thinking row is
  `.retired`. The reasoning paths stay, because a Mac with only the Thinking model on
  disk still runs it. The override rule still
  holds: a dev build can point the slot at a non-thinking model, never at a reasoning
  row, because only the two Thinking directories are recognised as reasoning
  (`CleanupModel.General.thinks(loadedFrom:)`).
- Reasoning tokens per case are kept (`LabCaseResult.reasoningTokens`) and the
  median goes in the run log. Latency already carries the cost in time.
- **Measured 2026-10-04 (M5, 24 GB, tool suite, 16 cases, run 5).** The shipped
  Qwen3-4B-Instruct-2507 scored 16/16 at 3.9 s p50. Qwen3-4B-Thinking-2507 scored
  15/16 at 10.7 s p50 (64 s p95, 328 reasoning tokens median); Qwen3-1.7B with
  reasoning scored 15/16 at 6.4 s p50. Each miss was a case still reasoning at the
  budget. **On first-turn tool choice, reasoning buys nothing and costs 2.7x the
  latency**, so do not re-run this to decide that question. Where reasoning could
  earn its cost is the turn that reads a tool result, which this suite does not
  ask; that needs `AgentToolEval`'s grounding case, not a bigger budget here.

### Measurement rules

- **One model resident at a time.** Two models loaded together share one GPU
  allocator, so neither one's peak is its own and the comparison silently becomes
  a comparison of load order. Each model is loaded, warmed, run, released, and
  MLX's buffer pool cleared before the next — which is why a four-model run pays
  four load times.
- **Peak GPU is a delta over the pre-load baseline, not MLX's raw high-water
  mark.** MLX accounts for the whole process, and the shipped cleanup model is
  usually already resident (Smart cleanup on), so the raw figure would charge its
  335 MB to every candidate — by a different amount depending on what else
  happened to be loaded. The run bar says so when that is the case.
- **GPU memory and process footprint are both reported, because they answer
  different questions.** `MLX.GPU.snapshot()` is what the model costs;
  `phys_footprint` is what the app costs the machine (Activity Monitor's number),
  and includes the ASR models and the UI. Either one alone misleads.
- **Memory is sampled at case boundaries, not on a timer.** A timer racing an MLX
  generation adds Metal traffic to the thing being measured; the peak comes from
  MLX's own high-water mark, so nothing is missed between samples.
- **ASR runs once per audio case, not once per model.** The recording does not
  change between models; only the cleanup does.
- **A suite that cannot load fails loudly.** A bench that quietly ran 40 of 92
  cases and reported 100% is worse than one that refuses to start.

### Suites

`cleanup` and `polish` (the same `cases.jsonl` through the two shipped prompts),
`destinations` (`flow-cases.jsonl`, one row per declared target — the target joins
the id, or three rows collide), `tools` (23 spoken commands, native tool schemas,
first turn only, **assistant-role models only**), `audio` (the committed
recordings through the real streaming transcriber, scored on WER), and
`disfluency` (`disfluency-cases.jsonl`, 250 public DisfluencySpeech turns through
the light prompt, each passing on `max_reference_wer`; see `eval/README.md`). Its
bars are measured from the deterministic passes' output, the text the model is
handed, and `DisfluencySuiteTests` both writes them and fails when the committed
file no longer matches what the passes give.

### Arena

`LabArena` turns a run into head-to-head ratings: every pair of models meets on
every case, a pass beats a fail, two equal verdicts go to the output closer to
the case's `reference`, and the points are fit with Bradley-Terry onto the Elo
scale. A case whose pass rule *is* a word-error limit (`max_reference_wer`) is
decided on word error and the margin alone, because ruling on its pass first made
a hair across the bar a full win and a large gap on one side of it a tie. The headless bench prints it after the score table when a run has two or
more models. It is a fit, not a running Elo, so case order cannot move it, and
each pair carries one virtual tie so an unbeaten model stays finite.

**The Arena tab** (`LabArenaView`, `LabArenaBoard`) is layout B of the mocks the
owner was shown on 2026-10-17: a ratings table, one row a model, with the rating,
a 95% interval bar, pass count, p50 and peak GPU, and the W/L/T record under the
name. The primary button puts the picked row in the slot the suite measured
(`LabController.use`, so the same three fences apply), or hands the slot back to
what ships. Rules:

- **One table decides every case** (`LabArena.Table`): the bench printout, the
  tab, the interval and the vote queue all read it, so they cannot rank a case
  differently. `LabArena.standings` is a wrapper over it.
- **A vote replaces the tie it decides; it does not add a point beside it.** It is
  stored by case and unordered pair (`LabArenaVote`, `first` < `second`), and read
  either way round, so the sheet's shuffled sides cannot flip its meaning. "Both
  wrong" scores as a tie and is kept apart, because it names a case worth adding to
  a suite.
- **The vote queue is ties whose words differ, one pair a case, best-rated pair
  first**, and never a pair already voted. Identical outputs (after whitespace) are
  left out: there is nothing to pick. Sides are shuffled by a stable hash of the
  case id (`Table.coin`), not `hashValue`, which is seeded per process.
- **Names show only for the vote just cast** ("Last vote: A was ..."), never for the
  duel on screen.
- **The interval is 200 bootstrap resamples of the cases, seeded** (`SplitMix64`),
  so the same run shows the same bars on every render. Overlapping bars are not a
  ranking. The board is cached on run id, model count and vote count
  (`LabController.arenaBoard`), because it refits 200 times; the caches are
  `@ObservationIgnored` since they are written while a view reads.
- **Votes live in `ModelLab/votes/run-<id>.json`, beside the runs folder, not in
  it**: `LabRunStore.reload` decodes every `.json` in the runs folder as a run. A
  snapshot seed reads and writes votes in memory only.
- Renders: `panel-lab-arena.png` (four invented models, six cases) and
  `panel-lab-arena-vote.png` (the sheet after one vote). Not checked in the live
  app: the number keys 1 to 4 and Esc in the sheet.

### Testing

`ModelLabTests` covers the pure half — catalogue, paths, loader, statistics,
comparison, run store, export shape, and the override's fences. **MLX cannot run
under `swift test`**, which is why the decisions live in pure types and only
generation sits behind the actor; `LabMemorySource` is the seam for the same
reason. The page renders headlessly as `panel-lab.png` and
`panel-lab-leaderboard.png` from mock data seeded by `SnapshotMode`
(`seedForSnapshot` never writes to disk).
