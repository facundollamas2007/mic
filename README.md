# Mic

An iPhone app that records all day and keeps track of everything it missed.

iOS can stop a recording without telling anyone: a call takes the microphone, the process dies, or the input keeps
delivering buffers of exact zeros. Mic treats every one of those as a gap with a start, an end and a reason, and shows
how much of the day was really captured.

> **Status:** early pilot. The core is tested on macOS; the test of whole days on a real phone has not started.

## How it works

- **State machine.** Every interruption, retry and pause goes through one pure, tested type
  ([`CaptureStateMachine`](Packages/CaptureCore/Sources/CaptureCore/CaptureStateMachine.swift)).
- **Signal monitor.** Notices a microphone that stopped working without an error.
- **Encrypted segments.** One minute of Opus per file, a new AES-256-GCM key for each, wrapped by a key that never
  leaves the device. A crash loses about a second, and edited, reordered or cut files are detected.
- **Journal and report.** Coverage, gaps and battery use are computed from an append-only log that never contains
  anything that was said.
- **Dead man's notice.** A local notification is scheduled ahead and pushed back while recording works, so it appears if
  the app dies.

No servers, no accounts, no third-party dependencies. Recordings are deleted after seven days.

## Build

Requires Xcode 27.3 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
cd Packages/CaptureCore && swift test     # core tests, no Xcode needed

# Scripts/local.env
export MIC_TEAM_ID=<your Apple development team>
export MIC_DEVICE=<identifier from: xcrun devicectl list devices>

Scripts/install-iphone.sh                 # over WiFi if the phone is already paired
```

## Recording other people

Many places require the consent of everyone being recorded. Ask first, and check the law where you live.
