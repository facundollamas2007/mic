# Mic

Personal iPhone app (iOS 27) that records conversations all day, keeps track of whatever it missed, and
later turns them into transcripts by conversation and speaker. Not published on the App Store.

User-facing text is in Spanish, formal register. Code, comments and docs are in English.

## Status

1. **Recorder pilot (current).** Records continuously and measures what is lost and what it costs in battery.
   Builds and installs; the three-day test on a real phone has not started.
2. Voice detection (FluidAudio with Silero, on the CPU). First only marks what it would discard.
3. Pairing with a PC at home and upload while charging. **Written and tested end to end on one Mac** with invented
   audio; not deployed to the PC, and never tried with the phone.
4. Transcription and speaker separation on the PC, with local models.
5. Conversations in the app. Summaries stay **unconnected to any AI**: only the data contract exists.

## Commands

```sh
cd Packages/CaptureCore && swift test      # works without Xcode
Scripts/test-sync.sh                       # phone upload code against a real local server
cd Server && uv run pytest && uv run mypy && uv run ruff check .
Scripts/typecheck-app.sh                   # type-checks the iOS app without Xcode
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
| Encrypted segment file format | `CaptureCore/Segment.swift` |
| Listing, reading, exporting and deleting recordings | `CaptureCore/SegmentStore.swift` |
| Keychain access and the master key (this device only) | `CaptureCore/KeyVault.swift` |
| Diary of events and gaps; numbers derived from it | `CaptureCore/CaptureJournal.swift`, `CaptureReport.swift` |
| Errors | `CaptureCore/CaptureError.swift` |
| Pairing QR: parsing and the local-network-only rule | `SyncCore/PairingLink.swift` |
| HTTPS to the PC, certificate pinning | `SyncCore/ServerClient.swift` |
| What is left to send, and sending it | `SyncCore/Uploader.swift` |
| When to send | `App/Sync/SyncController.swift` |
| Server: API, format, storage, secrets, settings, errors | `Server/src/mic_server/*.py`, one module each |
| Audio session and microphone | `App/Capture/MicrophoneEngine.swift` |
| Running the recorder | `App/Capture/CaptureController.swift` |
| Notifications | `App/Capture/CaptureNotices.swift` |
| User-facing texts and formats | `App/UI/CaptureTexts.swift` |

## Rules

- Never lose audio silently: anything that stops the recording opens a gap in the journal with its reason.
- Audio is encrypted before it touches the disk. Never log recorded content, and never write it anywhere else except
  the temporary export the person asks for.
- The segment format is implemented twice, `CaptureCore/Segment.swift` and `Server/src/mic_server/segments.py`. Change
  both together and regenerate `Server/tests/fixtures` (see `StorageTests.swift`).
- Recordings only go to a computer on the local network that the person confirmed, never to the internet.
- A pause chosen by the person is never undone automatically.
- iOS cannot start the microphone from the background; resuming after an interruption is the only exception.
- Use the iOS 27 session notifications (`didBecomeInactive`, `resumptionRecommendation`), not the deprecated
  `interruptionNotification`.
- The signing team and the device live in `Scripts/local.env`, which is ignored by git.
