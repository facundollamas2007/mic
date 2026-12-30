# Mic

Personal iPhone app (iOS 27) that records conversations all day, keeps track of whatever it missed, and
later turns them into transcripts by conversation and speaker. Not published on the App Store.

User-facing text is in Spanish, formal register. Code, comments and docs are in English.

## Status

1. **Recorder pilot (current).** Records continuously and measures what is lost and what it costs in battery.
   Builds and installs; the three-day test on a real phone has not started.
2. Voice detection on the phone (Silero, on the CPU). Only audio with voices is compressed and kept, with two seconds
   before and ten after. Measured on a Mac: 3 s of CPU per hour of audio, against 27 s to compress it.
3. Pairing with a PC at home and upload once an hour while it answers, charging or not. **Written and tested end to
   end on one Mac** with invented audio; not deployed to the PC, and never tried with the phone.
4. Processing on the PC. The logic is written and tested with invented models (`Server/src/mic_server/processing.py`).
   **Missing: the real `SpeechDetector` and `Recognizer`**, which need the GPU, and a job that runs them after each
   hourly delivery (`/v1/sent-until`).
   **On the phone too**, at night while charging when the PC does not answer, or on demand: `ProcessingCore` (FluidAudio
   with Cohere Transcribe 2.0 Nano, Nemotron 3 Diarization and WeSpeaker) and `ConversationCore`. Logic tested with invented models. The
   button, the nightly run and the merged list are written; **the engine has never run**. Missing: measuring it on the
   phone, seeing a real night run, and carrying the names given on the phone over to the PC's version.
5. Conversations in the app. Screens written and seen on a Mac with invented data. Summaries stay **unconnected to
   any AI**: only the contract (`contract.py`, `Conversations.swift`) and an empty section exist.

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
- Recordings only go to a computer on the local network that the person confirmed, never to the internet.
- Time without segments is silence only if `listeningSince` says the phone was listening. Otherwise it is lost audio.
- It must run every day without being touched. `CheckCaptureIntent` exists for Shortcuts automations: it does nothing
  while recording works and brings the app to the front only if iOS closed it.
- A pause chosen by the person is never undone automatically.
- iOS cannot start the microphone from the background; resuming after an interruption is the only exception.
- Record through the audio queue, not `AVAudioEngine`: the engine stops on every route change (a car connecting) and iOS
  refused to start it again in the background. That silenced the first real evening of recording twice.
- After a route change iOS can stop the queue without any notice and suspend the app seconds later. That is why every
  route change asks for background time and checks that audio keeps arriving.
- When something stops the recording, read the `system` entries of the journal: they have the exact error codes.
- Power measured with Xcode attached keeps the processor awake. It compares setups; it is not the real daily cost.
- Use the iOS 27 session notifications (`didBecomeInactive`, `resumptionRecommendation`), not the deprecated
  `interruptionNotification`.
- The signing team and the device live in `Scripts/local.env`, which is ignored by git.
