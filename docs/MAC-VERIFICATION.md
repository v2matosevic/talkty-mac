# Mac dictation verification

This branch prepares an Apple Silicon test build of Talkty 1.5.1. The public
update feed remains unchanged. Use the successful CI run for the exact branch
commit. Its `Talkty-mac-verification` artifact contains a DMG, a SHA-256 file
and offscreen previews. The test build is ad-hoc signed. It has no Developer ID
notarization. The release workflow is separate.

## What changed

* The microphone opens before the volume fade and start sound. Meter updates
  coalesce when the UI is busy. Releasing push-to-talk while a permission
  prompt is pending prevents a late start.
* The app limits the wait for local recognition to 30 seconds, including idle
  model reload. Native work may take longer to release the decoder lock.
  Escape and the deadline discard late results. The overlay distinguishes
  recognition, prompt rewriting and history-only delivery.
* The main window keeps one failed or unusually short take in memory. The next
  such take replaces it. Retry uses the full audio, skips auto-paste and prompt
  rewriting, and respects the clipboard preference. It can use the same cloud
  model again, which can incur a charge, or a local model. Offline audio cannot
  switch to cloud on retry. Discard, a normal successful retry or quitting
  removes the slot. There is no on-disk recovery queue.
* History can show **Copy original** for wording changed by cleanup. The original
  is stored with that history entry. Routine logs omit dictation previews and
  provider response bodies. Existing files are unchanged.
* If the active app changes, Talkty skips auto-paste. If a newer copy arrives
  while recognition runs, Talkty leaves the clipboard alone. An application
  identity check cannot distinguish two fields inside one app.

## Continue on a Mac

1. Check the installed version and preserve existing settings, models, Keychain
   access and history. Check for local source edits before switching branches.
2. Verify the downloaded disk image with
   `shasum -a 256 -c Talkty-1.5.1.sha256` and `hdiutil verify Talkty-1.5.1.dmg`.
   A local build with an existing development identity is also possible using
   `Scripts/bootstrap.sh` and `TALKTY_VERSION=1.5.1 Scripts/make_app.sh release`.
   This produces `dist/Talkty.app` without replacing the installed copy.
3. Use a disposable document to check the first word, quiet endings, rapid
   stop and restart, push-to-talk, and Escape during recognition. Confirm the
   output volume returns. Check idle wakeup with a short take.
4. Change apps or copy another string while recognition runs. Check History
   for the result and verify the other app and clipboard were left alone.
5. Test Retry and Discard, changed wording, literal paths and spoken closing
   lines. Compare matched English and Croatian recordings, project names,
   corrections, numbers and prohibitions. Record delays separately from
   content errors. Cloud testing uses the configured provider and can cost money.

CI checks the native build and test suite, performs offline inference on the
whisper.cpp sample, renders SwiftUI offscreen, verifies the app signature and
checks the disk image. It cannot certify hardware permissions, microphone timing,
live paste, or recognition quality on a specific person's speech.
