# Talkty for macOS

[![CI](https://github.com/v2matosevic/talkty-mac/actions/workflows/ci.yml/badge.svg)](https://github.com/v2matosevic/talkty-mac/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-8B5CF6.svg)](./LICENSE)
[![Latest release](https://img.shields.io/github/v/release/v2matosevic/talkty-mac?color=8B5CF6&label=download)](https://github.com/v2matosevic/talkty-mac/releases/latest)
![Platform](https://img.shields.io/badge/platform-macOS%2014%2B%20%C2%B7%20Apple%20Silicon-8a8076.svg)
[![Windows version](https://img.shields.io/badge/also%20on-Windows-0a0a0a.svg)](https://github.com/v2matosevic/Talkty)

**Local speech-to-text for macOS, powered by Whisper.** Press Option+Q,
speak, then press it again. Talkty can copy your words, paste them at the cursor,
save them in History or add them to a Hephaestus draft. Local dictation works
offline without an account.

![Talkty, the floating recording pill turning speech into text](./docs/assets/hero.png)

> On Windows too? There is a native build over at
> **[Talkty](https://github.com/v2matosevic/Talkty)** (.NET, CUDA and Vulkan
> acceleration). Same idea, built the right way for each platform.

Talkty runs in the menu bar on Apple Silicon. The default local model uses
whisper.cpp with Metal. Cloud transcription and Prompting are optional.

## Recording

- Press Esc to discard a recording or cancel transcription and Prompting.
- During pauses, Talkty can start transcribing the entire recording locally.
  It stops obsolete work when you resume speaking. It uses an early result only
  if the final processed audio matches every sample.
- Turn on beam search in Settings to compare five alternatives during local
  decoding. This takes longer and may help with ambiguous speech. The faster
  single-pass decoder remains the default.
- In English, personal vocabulary takes priority over starter terms. You can
  edit spelling replacements in Settings.
- Talkty can lower other audio while you speak and boost a quiet microphone.
  After 15 idle minutes it can free the model and reload it as you start speaking.
- Search History for the final text or the original words of a prompted take.
  Clicking an entry copies it. The last 50 entries are stored as plain text in
  `~/Library/Application Support/Talkty/history.json`, including commands and
  dictation sent to drafts. Local diagnostic logs record timing and errors.

## Destinations and voice commands

Click the destination below the model name to select an open Hephaestus agent
draft. Talkty remembers the choice until you switch back or quit. It adds the
complete text for review without changing the clipboard or sending a turn.
Choose the regular output at the top to return to the clipboard, cursor or
History behavior configured in Settings.

If ADE cannot verify delivery, reopen the destination picker to retry or discard
the saved copy. Talkty encrypts pending copies in `CaptureOutbox` with a separate
Keychain key. Retrying preserves the original operation and destination even if
you selected another agent. Clearing History leaves these copies in place.

Voice commands are off by default. With a compatible local Hermes voice service
running, enable them in Settings and press Option+W to start and again to stop.
Hermes receives the text and foreground application name and can run actions
according to its configuration. Commands bypass Prompting, drafts and paste.
After an uncertain reply Talkty looks up the receipt once. Check what happened
before repeating the command yourself.

![The recording pill in each state: recording, transcribing, copied, and prompting](./docs/assets/pill-states.png)

---

## Requirements

- Apple Silicon Mac (M1 or later), macOS 14 or newer
- About 150 MB plus the model you choose (75 MB to 3.1 GB)

## Install

1. Download `Talkty.dmg` from the [latest release](https://github.com/v2matosevic/talkty-mac/releases/latest).
2. Open it and drag **Talkty** into **Applications**.
3. First launch: the app is self-signed (not yet notarized), so Gatekeeper will
   block it the first time. Either right-click and choose **Open**, or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Talkty.app
   ```
4. Allow microphone access when you first record. If you use **Auto-paste at
   cursor**, also enable Talkty in System Settings > Privacy & Security >
   Accessibility. The global hotkey works without Accessibility.

If dictation copies text but stops pasting after an update, press Command+V
to paste the current transcript. Open Talkty Settings > Behavior and check
the status under Auto-paste at cursor. Click Grant if access is missing.
If macOS still lists an older copy as enabled, remove that entry and add
`/Applications/Talkty.app` again. Try a new recording with the cursor in
the same app until the text appears.

> Notarized builds (no Gatekeeper prompt) and a Homebrew cask are on the roadmap.

---

## Models

| Tier | Model | Size | Notes |
|------|-------|------|-------|
| Fast | tiny.en / base.en | 75 / 142 MB | English, quick notes |
| Balanced | small.en | 466 MB | English, everyday |
| Balanced | **large-v3-turbo** | 1.6 GB | 99+ languages, the all-round pick (recommended) |
| Accurate | medium.en | 1.5 GB | English, high accuracy |
| Accurate | large-v3 | 3.1 GB | 99+ languages, highest accuracy |

Models download from HuggingFace into `~/Library/Application Support/Talkty/Models/`.

### Optional: Neural Engine acceleration

Talkty is built with Core ML, so it can run Whisper's encoder on the Apple Neural
Engine (lower power than Metal alone). It is opt-in per model. Generate the encoder once:

```bash
Scripts/make_coreml.sh base.en        # or large-v3-turbo, large-v3, ...
```

That pulls torch and coremltools via `uv` (no Xcode needed) and installs
`ggml-<model>-encoder.mlmodelc` next to the model. Whisper picks it up automatically
and falls back to Metal when it is absent. The decoder always runs on Metal.

---

## Cloud and Prompting (both opt-in)

Both features use one [OpenRouter](https://openrouter.ai) key stored in the
macOS Keychain. Requests can cost money.

- Selecting a cloud model sends recorded audio to a hosted model. Starting cloud
  transcription during pauses is a separate opt-in. It can upload audio before
  you stop and cost an extra request even if you cancel.
- Click the sparkle while recording to send the transcript to a hosted model
  that rewrites it as a coding prompt. If refinement fails, Talkty uses your
  original words. See [Prompting](./docs/PROMPTING.md).

![Prompting rewrites a rambling dictation into a structured prompt for a coding agent](./docs/assets/prompting.png)

For offline dictation, use a local model and leave Prompting and voice commands off.

---

## Build from source

```bash
brew install cmake                 # one-time build dependency
Scripts/bootstrap.sh               # vendor whisper.cpp (pinned) and build the Metal static libs
Scripts/make_app.sh release        # build, assemble, and sign dist/Talkty.app
open dist/Talkty.app
```

For stable Microphone and Accessibility grants across rebuilds, run
`Scripts/dev_identity.sh` once (it creates a local self-signed code-signing identity).
`make_app.sh` then signs with it automatically. `Scripts/make_app.sh release --install`
also copies the build into `/Applications`. If your installed copy uses an Apple
Development certificate, `--install` reuses it. The installer stops before
replacing a certificate-signed copy with an ad hoc build. To switch certificates
deliberately, set `TALKTY_SIGN_ID` to the new signing identity. macOS may ask
you to grant access again.

Tests run with `.build/debug/TalktyTests` after `swift build` (no Xcode required,
Command Line Tools plus `cmake` is enough). Optional integration checks use
environment variables on the same test executable.

- `TALKTY_CHECK_WHISPER=1` runs the public JFK sample on an installed Large v3
  Turbo model and checks cancellation, recovery and exact reuse.
- `TALKTY_CHECK_ADE=1` reads the installed ADE destination list without staging.
- `TALKTY_ADE_FIXTURE=/path/to/fixture` tests staging and replay against a running
  ADE `capture_fixture` example in a fresh isolated directory.

---

## Architecture

Swift 6 and SwiftUI over AppKit, with whisper.cpp (Metal, embedded shader) as the
only engine. See [CLAUDE.md](./CLAUDE.md) for the developer guide, the subsystem map,
and the hard-won gotchas (clean `_exit` teardown, first-load Metal compile, link order).

```
Sources/CWhisper     C bridge to whisper.h and ggml.h
Sources/TalktyKit    UI-agnostic logic (engine, audio, post-processing, services, models)
Sources/Talkty       The app (AppKit/SwiftUI shell, overlay, windows, state machine)
Tests/TalktyTests    Zero-dependency test harness (runs under Command Line Tools)
Scripts/             bootstrap, build_whisper, make_app, make_dmg, make_icon, dev_identity
```

---

## Contributing

Issues and pull requests are welcome. Start with [CONTRIBUTING.md](./CONTRIBUTING.md).
Keep `TalktyKit` UI-agnostic. The app layer owns all windows. Security policy and how
to report a vulnerability: [SECURITY.md](./SECURITY.md).

## License

[MIT](./LICENSE). Use it, fork it, ship it. Built by Marko Matošević at
[Version2](https://version2.hr).
