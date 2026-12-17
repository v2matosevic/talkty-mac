# Talkty 2 for Mac

Talkty stays in the menu bar. Click its microphone and choose Open Talkty, or
open the app again in Finder. The [Windows 2.0 release](https://github.com/v2matosevic/Talkty/releases/tag/v2.0.0)
sets the reference for the four tabs, recording meter, compact models and recovery.

## Startup and local updates

Enable Launch at login under Settings > General. macOS starts the app in the
menu bar when you sign in. To check the actual registration, run
`/Applications/Talkty.app/Contents/MacOS/Talkty --login-item status`.
A second launch cannot take over the profile, model or shortcut. The operating
system releases the profile lock on exit.

Quit between recordings, then run `Scripts/make_app.sh release --install`.
The installer uses the existing development signer, verifies the staged app
and replaces the installed bundle in a single filesystem operation. It leaves
no duplicate in `dist`. Untagged builds use the version in
`Scripts/build_version.sh`. An explicit `TALKTY_VERSION` or an exact release
tag takes precedence. The update feed follows publication separately.

## Dictate

Press Option+Q, speak and press it again. Escape cancels before delivery. You
can start speaking while the model loads. A recording keeps the configuration
it started with. The timer and eleven bars track capture. Five violet bars
indicate processing. On multiple displays, the overlay follows the foreground
window when its position is available.

In Settings, Recording controls the shortcut, hold mode, microphone and playback.
Lower playback keeps a fraction of the current level. At 70% volume, keeping
30% gives 21%. A manual adjustment during recording or restoration wins.
Delivery controls paste and clipboard output. Turn both off for History only.
Option+Shift+Q can paste the latest result if you enable it. If the destination
window or clipboard changes after Stop, check History.

## Find and correct words

Command+F focuses search. Use the arrow keys to select a result. Return copies
it and Command+Return opens details. You can also click the text for details,
or the copy icon to copy it. Hover to see Stop to text time, measured before
delivery. Recognition time can be longer when part of the work ran during
a pause. Details include original wording and a spelling editor.

Words holds hints, local replacements and learned capitalization. Add a hint
to put it ahead of the starter list. Local English hints have a 200-character
budget. The automatic and non-English modes omit the English prompt. Only
configured hints may be sent to a supported cloud recognizer, with a separate
opt-in. Learned names never go into the hint list.

Learning uses the original text of at most 50 recent results. Mixed-case names
need two different takes and a short list of product names needs three.
Conflicting spellings stay unchanged. Ignore a name or disable learning under
Words, Learned. Explicit replacements take precedence.

## Models and speed

New profiles select Turbo Q5. The 574 MB download is separate from the app.
The local catalog has ten Whisper models. The Mac uses Metal or CPU and supports
optional Core ML encoders. CUDA, Vulkan and the separate SenseVoice runtime
from Windows are absent. The Mac overlay uses AppKit and SwiftUI, so a stalled
main thread can delay meter updates. The Mac retains optional Prompting and
support for existing Hermes command configurations.

Faster finish checks the pause after applying microphone gain. If speech
interrupts a local attempt, subsequent pauses must last longer before another
attempt starts. Only an exact match of the
complete processed audio can be reused. Careful mode compares five alternatives.
The idle setting unloads a local model after 15 minutes. Switching to cloud
keeps one local model available for up to 90 seconds. Returning to the same
model and acceleration setting can reuse it.

OpenRouter speech, early cloud transcription and Prompting are optional.
Uploads and retries may cost money. Selecting a cloud model checks for a saved
key. The preparation time shown for cloud excludes network and provider time.
The Mac sends WAV audio. Cloud retries use the same provider unless you
explicitly choose local processing.

## History and recovery

History keeps 50 ordinary results plus starred items. Clearing unstarred history
leaves stars intact. The first history change after upgrading replaces the old
JSON array in `~/Library/Application Support/Talkty/history.json` with an
encrypted archive. Its key lives in this Mac's Keychain. Older versions cannot
read the archive. Export readable text before moving history to another Mac.
An unreadable archive is left intact. New entries then stay in memory only.

Failed recordings, gaps and unexpectedly short local results appear under
To retry. The newest local failure stays in memory until you retry it
successfully, discard it, replace it or quit. It cannot be uploaded. A separate
slot stores the latest failed cloud recording encrypted on this Mac. A retry
saves its result to History without pasting, prompting or sending a command.
A manual cloud retry asks for confirmation.

## Reproduce the checks

Run from the checkout after the whisper.cpp bootstrap. The test binary uses
an isolated pasteboard and the public Whisper sample. The renderer exercises
history navigation and copying in an isolated view model. Neither posts
keystrokes to the desktop.

```sh
swift build
models="$HOME/Library/Application Support/Talkty/Models"
TALKTY_CHECK_WHISPER=1 TALKTY_CHECK_Q5="$models/ggml-large-v3-turbo-q5_0.bin" .build/debug/TalktyTests
.build/debug/Talkty --render "$(mktemp -d)"
swift build -c release --product smoke
for model in large-v3-turbo large-v3-turbo-q5_0; do
  TALKTY_VOCAB=1 TALKTY_RUNS=5 /usr/bin/time -l .build/release/smoke \
    "$models/ggml-$model.bin" Vendor/whisper.cpp/samples/jfk.wav en
done
```

The timing tool loads one model, warms it once and reports the median of five
decodes. Peak process memory includes the model and working buffers. It differs
from the installed size, idle memory and time from Stop to paste.

## Local verification on 17 December 2026

On an Apple M5, the signed app occupied 3.9 MiB. Small English was active at
installation. The app reported the model ready after 2.27 seconds including
warmup. One separate benchmark process took 24.11 seconds to load, including
23.56 seconds loading the embedded Metal library. The app accepts recording
during preparation, but text still waits for the model.

The two sentences from the [Windows test script](https://github.com/v2matosevic/Talkty/blob/v2.0.0/talkty2/fixtures.ps1)
were synthesized directly to audio files on this Mac with Samantha and Alex.
The third recording was the public Whisper sample. These were five-run median
recognition times after warmup. They exclude capture, paste and model loading.

| Clip duration | Small English | Turbo Q5 |
| --- | ---: | ---: |
| 6.50 s | 0.609 s | 2.435 s |
| 8.56 s | 0.702 s | 2.367 s |
| 11.00 s | 0.942 s | 2.343 s |

Peak memory in this run was about 753 MB for Small English and 797 MB for
Turbo Q5. An earlier run of the same three clips measured 1.16 to 1.62 seconds
for Q5 and 1.29 to 1.44 seconds for full Turbo, with full Turbo peaking near
1.92 GB. Timings varied with conditions. Q5 reduced the footprint of multilingual
dictation. Small English was the faster choice for English on this machine.

The tests covered encrypted history round trips, unreadable archives, protected
text, audio gain, retry routing, cancellation and reuse, plus read-only ADE
discovery. The offscreen renderer exercised history search, selection, details
and copying on a private pasteboard. These checks do not establish live microphone
quality, receipt by a foreground editor or paid provider behavior.
