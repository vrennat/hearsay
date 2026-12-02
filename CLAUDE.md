# Hearsay: how the code meets the spec

`docs/SPEC.md` is the authority. This file records how the code meets it and why. Each entry is dated.

## Build

- 2026-10-23: Always `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build` and `... swift test`. `xcode-select` points at the Command Line Tools; mixing toolchains breaks the build.
- 2026-10-27: `swift-tools-version: 6.3` (was 6.4 for `.macOS(.v27)`; the floor is now 26, and Tanner's work Mac has Xcode with Swift 6.3.3; `AudioLoader.convert` wraps `fill` in `withoutActuallyEscaping` because 6.3 rejects the capture). Earlier: 6.4, platforms `.macOS(.v27)` (amendment: macOS 27 on Apple Silicon), Swift 5 language mode. FluidAudio is added with `traits: ["Diarizer"]` (updated 2026-12-01 for `0.18.5`, keeping ASR + VAD + Diarizer while dropping both TTS and the unused 8 MB NemoTextProcessing binary). See `docs/DEPENDENCIES.md` for the verified API survey.
- 2026-12-01: Pins are exact: FluidAudio `0.18.5` (`traits: ["Diarizer"]`), swift-argument-parser `1.8.2`, Sparkle `2.10.0`. Read `.build/checkouts/FluidAudio` before using any FluidAudio API; the README examples lag the source.

## Layout

- `Sources/HearsayCore/` — no microphone, no window. `Models/` (the four JSON files), `Store/` (folders, atomic writes, seed files), `Rendering/` (transcript, live and index Markdown), `Transcription/` (audio loading, Parakeet, segmentation), `Glossary/`, `Pipeline/` (import).
- `Sources/Hearsay/` — the app. A stub `main.swift` until step 2.
- `Sources/CrashSupport/` — C target for signal handlers. Empty stubs until step 8.
- `Sources/HearsayCLI/` — thin ArgumentParser CLI over HearsayCore: `import process cleanup compress rename title voices speakers hints retention dictate live-sim reindex lock unlock export`, every one with `--root`. Bare `hearsay` prints the help with one line per command. Run it with `swift run hearsay-cli ...`. `summaries <id>` (FoundationModels) prints one-line speaker summaries.
- 2026-10-23: **Amendment: Hearsay through and through.** App target and executable `Hearsay`, library `HearsayCore`, bundle id and logger subsystem `com.tannervass.hearsay`, log `~/Library/Logs/Hearsay.log`, CLI `hearsay`. The CLI's target is `HearsayCLI` and its product `hearsay-cli`, because APFS is case-insensitive: `Sources/hearsay` collides with `Sources/Hearsay`, and a `hearsay` binary would overwrite `Hearsay` in `.build`. The install script copies it to `~/.local/bin/hearsay`. `~/Meetings` and the file format are unchanged.
- `Tests/HearsayCoreTests/Fixtures/2026-10-01 0930 Fixture standup/` — a synthetic complete meeting folder (meeting, transcript, cleanup, live JSON plus live.md) with unknown keys and missing optionals. Reuse it; tests copy it into a temp root (`TestSupport.rootWithFixture`).
- 2026-10-23: `Tests/HearsayCoreTests/Fixtures/2026-09-15 1400 Old app sync/` imitates the old app's folder: `engine: "whisper"`, `echoCancellation`, `appVersion`, epoch `endedAt`, room-on-call `sys-*` speaker ids, `transcript.json` `formatVersion` 1 with no `voice`, no `stream` fields and `word` keys, a stale `cleanup.json`, `live.json`/`live.md`, no `audio/`. `OldFormatTests` loads, renders, reindexes and runs `VoiceBackfill` (`voices --apply`) on it. **It is derived from the spec's descriptions, not checked against a real old folder**; copy one from the earlier Mac into a scratch root and run `reindex` and `voices` to confirm.

## Data rules

- 2026-10-23: **Amendment: Parakeet is the only engine.** No WhisperKit dependency, no engine setting, no `--engine` flag. `engine` stays in `meeting.json` and `transcript.json` (always `parakeet`) so old folders decode. No `Transcriber` protocol: with one engine it would be dead flexibility; code uses `ParakeetTranscriber` directly.
- 2026-10-23: `transcript.json` is the single source of truth. `transcript.md`, `transcript.raw.md`, `index.md`, `index.jsonl` are always regenerated (`TranscriptRenderer.write`, `IndexRenderer.reindex`); no code path edits Markdown.
- 2026-10-23: A cleanup applies only when `cleanup.sourceProcessedAt` equals `transcript.processedAt` (within 0.5 ms, to survive millisecond rounding). A stale cleanup is ignored silently and `cleaned_by:` is omitted. `transcript.raw.md` is always verbatim. `cleaned_by:` shows `cleanup.method` (default `hearsay`).
- 2026-10-23: Every model decodes with `decodeIfPresent` and defaults, and ignores unknown keys, so old-app folders open without migration. Unknown `status` values read as `failed`. `Word` also accepts `word` for `text`. A missing `stream` is inferred from a `sys-` id prefix.
- 2026-10-23: Dates are ISO 8601 with fractional seconds on write; reads accept with or without fractions, and numeric epoch seconds.
- 2026-10-23: Every write is atomic: temp file in the same folder, then `replaceItemAt`/`moveItem`.
- 2026-10-23: The meeting id is the folder name, `yyyy-MM-dd HHmm <title slug>` (local time, up to 8 words / 60 chars, `-2` suffix on collision). `loadMeeting` overwrites any stored `id` with the folder name.
- 2026-10-23: `MeetingStore(root:)` takes an explicit root; it is never persisted. `prepare()` seeds `CLAUDE.md` and `glossary.txt` only when missing. During development always pass `--root` under scratch; never touch `~/Meetings`.
- 2026-10-23: `saveLive` writes `live.json` and `live.md` and never touches `meeting.json`.
- 2026-10-23: `named: true` means every main speaker has a name; a main speaker has at least 5% of its stream's talk time (spec's threshold for counting voices). The index shows named/main counts.
- 2026-10-23: Glossary: `wrong => Right` lines, `#` comments; whole-word, case-insensitive. A replacement with capitals is written as typed; an all-lowercase replacement copies the match's capitalisation. Applied to utterance text only; word timings keep the engine's spelling.

## FluidAudio 0.18.5 API used

- `AsrModels.downloadAndLoad(version: .v3)` downloads (first run only) and loads Parakeet TDT v3.
- `AsrManager(config: .default)` (an actor), then `loadModels(_ models: AsrModels)`.
- `transcribe(_ samples: [Float], decoderState: inout TdtDecoderState)` returns `ASRResult` (`text`, `tokenTimings: [TokenTiming]?`, `processingTime`).
- `CtcModels.downloadAndLoad(variant: .ctc110m)` + `VocabularyBoostingSession(vocabulary: CustomVocabularyContext(terms:), ctcModels:, thresholds:)` (`VocabBooster`) acoustically rescores candidate sound-alikes from `glossary.txt`, attendees and confirmed speaker names in 30 s word-boundary windows (`ParakeetTranscriber`) and on dictation (`Thresholds(cbw: 0, minSimilarity: 0.7)`).
- `StreamingUnifiedAsrManager` uses `[70, 7, 7]` (1120 ms) for live meeting transcription and `[70, 7, 1]` (640 ms, falling back to `[70, 7, 7]` if offline) for dictation.
- `SortformerDiarizer` (16 kHz v2.1) + `OfflineDiarizerManager.embedSpans` + `PLDATransform` power `LiveStreamDiarizer`, `LiveVoiceClusterer`, and `PLDASpanEmbedder` (`Speaker.pldaRho`, `KnownVoices`, `Voiceprint`).
- `TdtDecoderState.make(decoderLayers: models.version.decoderLayers)` for a fresh state per clip.
- `buildWordTimings(from: [TokenTiming]) -> [WordTiming]` (`word`, `startTime`, `endTime`) merges SentencePiece pieces into words.
- Clips under 0.3 s throw `ASRError.invalidAudioData`; `ParakeetTranscriber` pads anything under 1 s with silence.
- Batch Parakeet returns one text for the whole clip; `Segmenter` splits words into utterances at 0.8 s pauses, sentence ends with a 0.3 s gap, or 30 s.

## Import

- 2026-10-23: `hearsay import` copies the source file unchanged to `audio/mic.<ext>` as stream `mic` (sample rate and channels recorded in `meeting.json`), decodes it with `AudioLoader` (AVAudioConverter to mono 16 kHz Float), transcribes, writes one speaker `mic-1` labelled `Me` (diarization is step 4), applies the glossary, renders and reindexes. AAC compression is step 3.


## Detailed references (read on demand)

- `docs/SPEC.md` — authoritative specification.
- `docs/spec-implementation.md` — subsystem design and invariants: Pipeline, Titles, Live/Retention/Hints/Dictation, Recording & UI, Meeting UI & Settings, Encryption, HIG/Accessibility, App Store sandbox spike, macOS 27 polish, Icons, Standard menu, Main window, Speaker colours & timeline.
- `docs/development-log.md` — dated implementation notes and measurements (2026-10-27 through 2026-12-01: real-use fixes, 0.1.3 self-update, live transcript, live call diarizer, 0.1.6 export, 0.1.7 live assignment, silent output/long system track, 0.2.0 FluidAudio 0.18.5 diarization, PLDA voice recognition, vocab boosting, idle model unloading, pure tap-only CoreAudio stability, dictation AX upgrades & idle call prompt).
