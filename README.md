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
- **Voice filter.** Silero VAD runs on the CPU and only audio with voices is kept, with a margin on both sides. If the
  detector fails, everything is kept.
- **Encrypted segments.** One minute of Opus per file, a new AES-256-GCM key for each, wrapped by a key that never
  leaves the device. A crash loses about a second, and edited, reordered or cut files are detected.
- **Journal and report.** Coverage, gaps and battery use are computed from an append-only log that never contains
  anything that was said.
- **Dead man's notice.** A local notification is scheduled ahead and pushed back while recording works, so it appears if
  the app dies.

Recordings are deleted from the phone after seven days. The app has no account and no cloud. Its only third-party
package is [FluidAudio](https://github.com/FluidInference/FluidAudio), which runs the speech models on the phone; the
bundled Silero VAD model is MIT licensed.

## Processing on the phone

When the paired computer does not answer, the phone transcribes, separates speakers and builds the conversations itself:
at night while charging, or at any time with a button. The models (634 MB, pinned by SHA-256) are the only thing it
downloads. Recordings and results stay on the phone, encrypted. Not yet measured on a real phone.

## The computer at home

`Server/` is a small service for the person's own Linux computer. The phone pairs once with a single-use code and then
delivers finished recordings every hour over TLS, accepting only the certificate it saw when pairing. It can be reached on
the local network, or from outside through one address that passes the sealed traffic on.

The computer transcribes on its graphics card, tells voices apart and recognizes the ones that have a name. Once a day a
language model on the same computer reads the conversations and files what matters: fights, things to do, things to talk
about, promises, decisions, dates and facts, each with the exact lines it comes from. Everything ends up on the phone and
in one folder per day. It shares the card politely: if anything else is using it, the work waits.

```sh
cd Server
export MIC_BIND_HOST=192.168.1.10 MIC_PUBLIC_HOST=192.168.1.10
uv run mic-server serve
uv run mic-server pair     # in another terminal
```

## Build

Requires Xcode 27.3 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
cd Packages/CaptureCore && swift test     # core tests, no Xcode needed
Scripts/test-sync.sh                      # upload, end to end

# Scripts/local.env
export MIC_TEAM_ID=<your Apple development team>
export MIC_DEVICE=<identifier from: xcrun devicectl list devices>

Scripts/install-iphone.sh                 # over WiFi if the phone is already paired
```

## Recording other people

Many places require the consent of everyone being recorded. Ask first, and check the law where you live.
