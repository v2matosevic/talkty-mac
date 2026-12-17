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

[Download Talkty for Mac](https://github.com/v2matosevic/talkty-mac/releases/latest)
or read the [Talkty 2 guide](./docs/TALKTY-2.md). The Mac app uses Swift, AppKit
and whisper.cpp with Metal on Apple Silicon.

## Recording

- Press Esc to discard a recording or cancel transcription and Prompting.
- During pauses, Talkty can start transcribing the entire recording locally.
  It stops obsolete work when you resume speaking. It uses an early result only
  if the final processed audio matches every sample.
- Turn on Careful mode under Settings > Speed to compare five alternatives during local
  decoding. This takes longer and may help with ambiguous speech. The faster
  single-pass decoder remains the default.
- In English, personal vocabulary takes priority over starter terms. You can
  edit spelling replacements in Words.
- Talkty can lower other audio while you speak and boost a quiet microphone.
  After 15 idle minutes it can free the model and reload it as you start speaking.
- Use Command+F to search History. Return copies a result. Command+Return
  opens details. Star a result to keep it beyond the 50 ordinary entries.
  Talkty 2 encrypts history when you first change it. Exported text is readable
  by anyone with access to the exported file.
- Failed takes appear in To retry. Local audio stays in memory. A failed
  cloud take can be saved encrypted on this Mac. Retries go to History only.

## Destinations and voice commands

Click the pointer next to the model name to select an open Hephaestus agent
draft. Talkty remembers the choice until you switch back or quit. It adds the
complete text for review without changing the clipboard or sending a turn.
Choose the regular output at the top to return to the clipboard, cursor or
History behavior configured in Settings.

If ADE cannot verify delivery, reopen the destination picker to retry or discard
the saved copy. Talkty encrypts pending copies in `CaptureOutbox` with a separate
Keychain key. Retrying preserves the original operation and destination even if
you selected another agent. Clearing History leaves these copies in place.

New installations leave the old voice command shortcut off. If you enabled
Hermes commands in 1.x, you can turn them off under Settings > Recording.

---

## Requirements

- Apple Silicon Mac (M1 or later), macOS 14 or newer
- Space for the app and your local models (78 MB to 3.1 GB per model)

## Install

If you're upgrading from 1.x, export any history you want to keep separately
and quit Talkty before replacing it. The first change to History encrypts the
archive using a key in this Mac's Keychain. Running 1.x again on the same
profile can overwrite that archive. Your existing models and settings carry over.

1. Download the `.dmg` file from the [latest release](https://github.com/v2matosevic/talkty-mac/releases/latest).
2. Open it, drag **Talkty** into **Applications** and open it from there.
3. If macOS blocks the first launch, review the warning and follow
   [Apple's instructions for opening downloaded apps](https://support.apple.com/en-us/102445).
4. Allow microphone access when you first record. If you use **Auto-paste at
   cursor**, also enable Talkty in System Settings > Privacy & Security >
   Accessibility. The global hotkey works without Accessibility.
5. On a new installation, open Models and download a local model. Turbo Q5
   supports multiple languages and needs 574 MB. Press Option+Q to start
   recording and press it again to finish.

If dictation copies text but stops pasting after an update, press Command+V
to paste the current transcript. Open Talkty Settings > Delivery and check
the status under Auto-paste at cursor. Click Grant if access is missing.
If macOS still lists an older copy as enabled, remove that entry and add
`/Applications/Talkty.app` again. Try a new recording with the cursor in
the same app until the text appears.

> Notarized builds (no Gatekeeper prompt) and a Homebrew cask are on the roadmap.

---

## Models

| Tier | Model | Size | Notes |
|------|-------|------|-------|
| Balanced | Turbo Q5 | 574 MB | Multilingual, default for new installs |
| Balanced | Large v3 Turbo | 1.62 GB | Multilingual, full weights |
| Fast | Tiny / Base | 78 / 148 MB | English |
| Fast | Small Q5 | 190 MB | English |
| Balanced | Small / Medium Q5 | 488 / 539 MB | English |
| Balanced | Distil Large v3 | 1.52 GB | English |
| Accurate | Medium | 1.53 GB | English |
| Accurate | Large v3 | 3.1 GB | Multilingual |

Models download from Hugging Face into `~/Library/Application Support/Talkty/Models/`.
Talkty checks SHA-256 before accepting each new download.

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
  you stop and cost an extra request even if you cancel. Sending configured
  vocabulary hints is also optional. Learned spellings stay on your Mac.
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
Scripts/make_app.sh release        # local build from this checkout
open dist/Talkty.app
```

For stable Microphone and Accessibility grants across rebuilds, run
`Scripts/dev_identity.sh` once (it creates a local self-signed code-signing identity).
`make_app.sh` then signs with it automatically. `Scripts/make_app.sh release --install`
installs the build in `/Applications` and removes the extra app from `dist`.
Quit Talkty between takes before installing. Enable Launch at login under
Settings > General to start in the menu bar at sign-in. If your installed copy uses an Apple
Development certificate, `--install` reuses it. The installer stops before
replacing a certificate-signed copy with an ad hoc build. To switch certificates
deliberately, set `TALKTY_SIGN_ID` to the new signing identity. macOS may ask
you to grant access again.

Tests run with `.build/debug/TalktyTests` after `swift build` (no Xcode required,
Command Line Tools plus `cmake` is enough). Optional integration checks use
environment variables on the same test executable.

- `TALKTY_CHECK_Q5=/path/to/ggml-large-v3-turbo-q5_0.bin` tests automatic language detection and pause reuse.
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
