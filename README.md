<div align="center">

<img src="assets/banner.png" alt="XooMe" width="640" />

# XooMe

**Native macOS audio capture, transcription, and AI-summarized memory bank — for meetings, calls, and the [Limitless Pendant](https://www.limitless.ai/).**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: macOS 14+](https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey.svg)]()
[![Swift 5.9+](https://img.shields.io/badge/swift-5.9%2B-orange.svg)]()
[![Website: xoome.io](https://img.shields.io/badge/website-xoome.io-7c3aed)](https://xoome.io)

</div>

---

XooMe is a single Mac app that does three things end-to-end, with no cloud account required:

1. **Captures system audio** from any Mac app — Brave, Chrome, Zoom, Teams, TeamSpeak, Discord, anything — using **ScreenCaptureKit** natively. No BlackHole, no Wave Link, no virtual loopback driver.
2. **Captures from your Limitless / Omi Pendant** over Bluetooth Low Energy. Pairs once, syncs stored recordings off the on-device NAND on every reconnect, decodes Opus locally with **libopus**.
3. **Transcribes everything live** via Deepgram (Nova-2 with diarization), then runs Claude (or any OpenAI-compatible local LLM) to produce summaries and structured action items per transcript.

Everything is stored as plain JSON on disk under `~/Library/Application Support/XooMe/` — no telemetry, no cloud sync, no account.

## Why

The Limitless Pendant is a great piece of hardware that's locked into a single mobile app + cloud subscription. Macs already do excellent system-audio capture if you talk to ScreenCaptureKit directly. Both should work together, and neither should require a SaaS dependency.

XooMe is the result: a native macOS app that owns the BLE protocol to your pendant, decodes the audio locally, transcribes it through whichever provider you choose, and stores everything on your machine.

## Features

### Audio capture
- **System audio via ScreenCaptureKit** — captures everything Mac is playing, no third-party drivers
- **Mic mixing** — pick any Core Audio input device, mix it with system audio at the audio-thread level
- **Per-source gain & level meters** — independent volume + colored bar per source, applied live during recording
- **Audio file recording** — every session also writes an `.m4a` (16 kHz mono AAC) alongside the transcript

### Pendant (Limitless / Omi)
- **One-tap BLE pairing** — TimeSync write triggers the macOS pair dialog; bond persists across launches
- **Auto-reconnect** — pendant comes back into range, app reconnects without intervention
- **NAND sync** — pulls stored audio pages on reconnect, ACKs them so the pendant frees flash storage
- **libopus decoder** — handles every codec mode the pendant emits (CELT WB / Hybrid / FB at 10 ms or 20 ms)
- **Encounter clustering** — recordings within 5 minutes are grouped into one encounter card in the Lifelog
- **Firmware-flag-driven session boundaries** — uses the pendant's own `did_start_recording` / `did_stop_recording` flags

### Transcription & AI
- **Deepgram WebSocket streaming** — Nova-2 model with diarization, punctuation, smart formatting, interim results
- **Anthropic Claude for summarization + action items** — Haiku 4.5, Sonnet 4.6, or Opus 4.7
- **Bring your own LLM** — point AI at any OpenAI-compatible endpoint (Ollama, vLLM, OpenRouter, your own cluster)
- **Structured action items** — extracted as JSON with team-level + per-person buckets

### Privacy
- All data stored locally in `~/Library/Application Support/XooMe/`
- One `.json` per transcript, one `.m4a` per recording — easy to back up, easy to inspect, easy to delete
- API keys live in your local config file, never transmitted except to the providers you've chosen
- No telemetry, no analytics, no remote logging
- Notarized by Apple, hardened runtime enabled

## Install

### Pre-built (recommended)

Grab the latest signed and notarized DMG from [Releases](https://github.com/ArgentAIOS/xoome/releases). Drag XooMe.app into `/Applications/` and launch.

First launch will prompt for:
- **Microphone access** — needed for mic capture
- **Screen Recording access** — needed for ScreenCaptureKit's system audio (approve in System Settings → Privacy & Security → Screen Recording → XooMe, then quit and relaunch — macOS requires the relaunch)
- **Bluetooth access** — only if you use a pendant

### Configure

Open Settings (⌘,) and paste:
- A **Deepgram API key** (free tier works for testing) → for transcription
- An **Anthropic API key** (optional) → for AI summaries and action items, OR enable "Bring your own model" for a local LLM endpoint

## Build from source

Requirements:
- macOS 14+ (we develop on 26)
- Xcode 15+ with Swift 5.9 toolchain
- Homebrew with `libopus` installed: `brew install opus`

```bash
git clone https://github.com/ArgentAIOS/xoome.git
cd xoome

# Run from source (no signing — fastest dev loop)
swift run

# Or build a proper signed .app bundle
./build-app.sh                          # build + sign
./build-app.sh --notarize               # build + sign + notarize + staple
./build-app.sh --notarize --dmg         # also produce a notarized DMG
./build-app.sh --run                    # build + sign + launch
```

The build script defaults to a personal Developer ID. To override:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
APPLE_KEYCHAIN_PROFILE="YourNotarytoolProfile" \
TEAM_ID="TEAMID" \
./build-app.sh --notarize --dmg
```

## How it works (architecture)

```
┌─────────────────────────────────────────────────────────┐
│ XooMe.app (SwiftUI + AppKit menu bar item)               │
└──┬───────────────────┬───────────────────────┬──────────┘
   │                   │                       │
   ▼                   ▼                       ▼
ScreenCaptureKit  AVAudioEngine          CoreBluetooth
(system audio)    (mic input)            (pendant BLE)
   │                   │                       │
   └─────────┬─────────┘                       ▼
             │                          PendantWire
             ▼                          (protobuf)
       16 kHz mono mix                       │
             │                               ▼
             │                          libopus decoder
             │                               │
             └───────────────┬───────────────┘
                             ▼
                  Deepgram WebSocket
                  (live PCM streaming)
                             │
                             ▼
                   TranscriptRecord JSON
                             │
                             ▼
                  Anthropic Claude
                  (summary + action items)
```

## Roadmap

- [ ] Encounter detection beyond time-gap (speaker clustering with voiceprints, topic continuity)
- [ ] "Ask XooMe AI" — chat across all transcripts as a unified memory bank (RAG)
- [ ] Real integrations: Google Calendar trigger, Obsidian sync, Cursor context, Linear/Slack export
- [ ] Live captioning overlay (always-on-top window during meetings)
- [ ] Offline transcription via local Whisper + local LLM
- [ ] Multi-language support
- [ ] Sparkle auto-update

See [issues](https://github.com/ArgentAIOS/xoome/issues) for what's being decided next.

## Credits & acknowledgements

- **[BasedHardware/omi](https://github.com/BasedHardware/omi)** — the open-hardware lineage and reference Dart/Swift clients that made the Limitless Pendant BLE protocol reverse-engineerable.
- **Deepgram** — best-in-class streaming ASR.
- **Anthropic** — Claude for summary + action item extraction.
- **xiph.org / libopus** — the only Opus decoder that handles every mode the pendant emits.
- **Apple** — ScreenCaptureKit removes the entire BlackHole-installation-friction story for macOS audio capture.

## License

MIT — see [LICENSE](LICENSE). Use it, fork it, sell it, build a business on it.

---

<div align="center">
<a href="https://xoome.io">xoome.io</a> · <a href="https://github.com/ArgentAIOS/xoome/releases">Releases</a> · <a href="https://github.com/ArgentAIOS/xoome/issues">Issues</a>
</div>
