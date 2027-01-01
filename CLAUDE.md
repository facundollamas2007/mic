# Mic

Personal iPhone app (iOS 27) that records conversations all day, keeps track of whatever it missed, and
later turns them into transcripts by conversation and speaker. Not published on the App Store.

User-facing text is in Spanish, formal register. Code, comments and docs are in English.

## Status

In daily use since 2026-12-29 on one phone and one computer.

1. **Recorder.** Records continuously in the background. Ran 40 hours without loss; still being watched for days.
2. **Voice detection on the phone** (Silero, on the CPU). Only audio with voices is compressed and kept, with two
   seconds before and ten after.
3. **Delivery.** Once an hour, charging or not. At home over WiFi, or from anywhere through the one address built into
   the app, which passes sealed traffic on to the computer.
4. **The computer** (`Server/`). Transcribes on the graphics card (Cohere Transcribe 2.0, BF16, about 100 times real
   time), separates voices (Nemotron 3 Diarization) and fingerprints them (WeSpeaker). Once a day it reads everything
   with its own language model and files what matters: fights, things to do, things to talk about, promises, decisions,
   dates and facts. One folder per day. Nothing said leaves it.
5. **The phone as a substitute**, at night while charging if the computer does not answer, or with a button. What it
   transcribes is transcribed again by the computer later, and the names given on the phone are carried over.
6. Next: measuring transcription errors on real audio, a second model for doubtful stretches, and ReDimNet2 for voices.

## Battery, measured

iPhone 16 Pro Max, 2026-12-29, screen off, whole phone, with Xcode's Power Profiler over WiFi (short runs: 51 and 103 settled
seconds): **3.3 % per hour recording, 1.45 % paused**, so recording costs about 1.8 points per hour. The app's own
processor use is about 0.02, so what costs is keeping the microphone open, not what is done with the audio. Asking iOS
for longer hardware buffers has no effect (it stays at 20 ms). To repeat it: `xcrun xctrace record --template 'Power
Profiler' --attach Mic`, started with the phone unlocked, and read the `SystemPowerLevel` table.

## Commands

```sh
cd Packages/CaptureCore && swift test      # works without Xcode
Scripts/test-sync.sh                       # phone upload code against a real local server
cd Server && uv run pytest && uv run mypy && uv run ruff check .
swift format lint --strict -r App Packages/CaptureCore/Sources Packages/CaptureCore/Tests
Scripts/install-iphone.sh                  # needs Xcode and Scripts/local.env
Scripts/deploy-server.sh                   # installs or updates the computer's side
```

`Mic.xcodeproj` and `App/Resources/Info.plist` are generated from `project.yml`; never edit them.

## Shared modules (reuse these, do not reinvent)

| Responsibility | Where |
| --- | --- |
| What the recorder is doing and how it reacts to every event | `CaptureCore/CaptureStateMachine.swift` |
| Detecting a microphone that died without an error | `CaptureCore/SignalMonitor.swift` |
| Opus encoding and decoding (system codec, no libopus) | `CaptureCore/OpusCodec.swift` |
| What is worth keeping: detector and margins | `CaptureCore/VoiceDetector.swift` |
| Encrypted segment file format | `CaptureCore/Segment.swift` |
| Listing, reading, exporting and deleting recordings | `CaptureCore/SegmentStore.swift` |
| Keychain access and the master key (this device only) | `CaptureCore/KeyVault.swift` |
| Diary of events and gaps; numbers derived from it | `CaptureCore/CaptureJournal.swift`, `CaptureReport.swift` |
| Errors | `CaptureCore/CaptureError.swift` |
| Pairing QR: parsing and the local-network-only rule | `SyncCore/PairingLink.swift` |
| HTTPS to the PC, certificate pinning | `SyncCore/ServerClient.swift` |
| What is left to send, and sending it | `SyncCore/Uploader.swift` |
| Rules: hourly sending, what counts as night, whose version of a conversation wins | `SyncCore/ProcessingPlan.swift` |
| When to send | `App/Sync/SyncController.swift` |
| When to process on the phone, and stopping in time | `App/Processing/ProcessingController.swift` |
| Conversations: contract, requests and copy on the phone | `SyncCore/Conversations.swift` |
| Building conversations on the phone (twin of the server's logic) | `ConversationCore/{Timeline,Attribution,People,LocalProcessor}.swift` |
| Conversations and voices made on the phone, encrypted | `ConversationCore/LocalLibrary.swift` |
| Speech models: pinned list, download, checks | `ProcessingCore/ModelStore.swift`, `Scripts/update-model-manifest.py` |
| Transcribing, separating and fingerprinting voices on the phone | `ProcessingCore/SpeechEngine.swift` |
| A whole day: people, times and every finding | `SyncCore/DaySummary.swift` |
| Conversations: loading, naming, deleting | `App/Conversations/ConversationsController.swift` |
| Server: splitting the day, who said what, matching voices | `timeline.py`, `attribution.py`, `people.py` |
| Server: models, decoding audio, joining recordings | `speech.py`, `audio.py`, `stream.py` |
| Server: taking turns on the graphics card | `card.py` |
| Server: borrowing the language model, and its instructions | `reader.py` |
| Server: what is done when, days, and the folder of each day | `work.py`, `days.py`, `folders.py` |
| Where recordings may be sent | `AllowedHost` in `SyncCore/PairingLink.swift` |
| Names from the phone's version to the computer's | `ConversationCore/NameTransfer.swift` |
| How findings are shown | `App/Conversations/AnalysisViews.swift` |
| Server: API, format, storage, secrets, settings, errors | `Server/src/mic_server/*.py`, one module each |
| Audio session and microphone | `App/Capture/MicrophoneEngine.swift`, `AudioQueueSource.swift` |
| Alternative ways to open it, only to compare power | `App/Capture/AudioSetup.swift`, `CaptureSessionSource.swift` |
| Running the recorder | `App/Capture/CaptureController.swift` |
| Notifications | `App/Capture/CaptureNotices.swift` |
| User-facing texts and formats | `App/UI/CaptureTexts.swift` |

## Rules

- Never lose audio silently: anything that stops the recording opens a gap in the journal with its reason.
- Audio is encrypted before it touches the disk. Never log recorded content, and never write it anywhere else except
  the temporary export the person asks for.
- The segment format is implemented twice, `CaptureCore/Segment.swift` and `Server/src/mic_server/segments.py`. Change
  both together and regenerate `Server/tests/fixtures` (see `StorageTests.swift`).
- Phone and server build conversations with the same rules. `cases.json` runs in both test suites: change it first.
- Voice prints only compare within one model, so phone and PC must use the same one (WeSpeaker).
- Processing must never cost the recording. iOS closes background apps that use too much processor, so on the phone it
  runs only on screen or inside `BGProcessingTask` with external power. If the app dies in a night run, night runs stay
  off until the person turns them on again; a conversation that fails three times is left for the PC.
- `LocalLibrary` keeps every conversation in memory. Fine for months; revisit if the PC is never used.
- Recordings only go to the computer the person confirmed: on the local network, or at the one address built in with
  `MIC_HOME_HOST`. That address must only pass TLS on: the certificate is the computer's own and it is pinned.
- The graphics card is shared. Mic takes every lock or none, never waits holding one, and never stops a program of
  someone else. Transcribing and reading never overlap. If it is busy, work piles up.
- The language model is only used while nobody else needs it, and turned off only if Mic turned it on
  (`model-is-ours` says so even after a run is killed).
- Summaries name people as {A}, {B}; names are filled in when shown. Every finding cites real turns.
- A day ends at 5 in the morning, in the phone's time zone. `days.py` and `ProcessingPlan.day` must agree.
- Deleting must reach everything: text, audio, voices, the day's text and its folder, on both sides.
- Time without segments is silence only if `listeningSince` says the phone was listening. Otherwise it is lost audio.
- It must run every day without being touched. `CheckCaptureIntent` exists for Shortcuts automations: it does nothing
  while recording works and brings the app to the front only if iOS closed it.
- A pause chosen by the person is never undone automatically.
- iOS cannot start the microphone from the background; resuming after an interruption is the only exception.
- Record through the audio queue, not `AVAudioEngine`: the engine stops on every route change (a car connecting) and iOS
  refused to start it again in the background. That silenced the first real evening of recording twice.
- After a route change iOS can stop the queue without any notice and suspend the app seconds later. That is why every
  route change asks for background time and checks that audio keeps arriving.
- In the background iOS refuses to open the microphone (`560557684`), so a wrong "no audio" report must never close one
  that works. Reports from before it was opened are ignored, and a silent one is nudged before it is closed.
- Transcription is told the language (Spanish). Left to guess, it wrote other languages with audio from a pocket.
- Raise `ProcessingController.engineVersion` when transcription improves: what still has audio is redone.
- When something stops the recording, read the `system` entries of the journal: they have the exact error codes.
- Power measured with Xcode attached keeps the processor awake. It compares setups; it is not the real daily cost.
- Use the iOS 27 session notifications (`didBecomeInactive`, `resumptionRecommendation`), not the deprecated
  `interruptionNotification`.
- The signing team and the device live in `Scripts/local.env`, which is ignored by git.
