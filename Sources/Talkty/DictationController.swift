import AppKit
import TalktyKit

/// The recording state machine. Wires the global hotkey to: capture → whisper →
/// post-process → clipboard/auto-paste → overlay + history. Ported from the
/// Windows MainViewModel/MainWindow orchestration.
///
/// Every take gets a `takeID`. ESC during transcription or Prompting bumps it, so a
/// result that lands afterwards is discarded instead of pasted. The idle timer frees
/// the model's memory after a quiet spell; the reload starts when the next recording
/// starts, overlapping with the user speaking, and the take awaits it before decoding.
@MainActor
final class DictationController {
    private let state: AppState
    private let settings: SettingsStore
    private let history: HistoryStore
    private let overlay: OverlayController

    private let audio = AudioCaptureService()
    let transcription = TranscriptionService()
    private let promptRefiner = PromptRefinementService()
    private let clipboard = ClipboardService()
    private let autoPaste = AutoPasteService()
    private let ducking = VolumeDuckingService()
    let hotkey = HotkeyService()

    private var timer: Timer?
    private var startedAt: Date?
    private var resetWork: DispatchWorkItem?
    /// When the last successful auto-paste landed, and whether the current take began
    /// soon enough after it to count as continuous dictation (→ prepend a space).
    private var lastPasteAt: Date?
    private var continuesPreviousTake = false

    /// Bumped on every start and on cancellation during transcription. A finishing take carries the id it
    /// started with; a mismatch means it was cancelled and its output is dropped.
    private var takeID = 0
    private var takeSettings = AppSettings()
    private var takeDestination: DraftDestination?
    private var early: EarlyTranscription?
    private var polling: Task<Void, Never>?
    private var pendingPermission = false
    private var pendingSettings = false
    private var modelWork: Task<Bool, Never>?
    private var modelGeneration = 0
    private var transcribeTask: Task<Void, Never>?

    /// Idle model eviction (see `Constants.modelIdleUnload`).
    private var idleTimer: Timer?
    private var unloadedForIdle = false
    private var cloudExpiry: Task<Void, Never>?
    private var stoppedAt = 0.0
    private var stopToText = 0.0
    private var pasteTarget: PasteTarget?
    private var lastTarget: PasteTarget?
    private var recoveryWrite: Task<Void, Never>?
    private var retryID: UUID?


    init(state: AppState, settings: SettingsStore, history: HistoryStore, overlay: OverlayController) {
        self.state = state
        self.settings = settings
        self.history = history
        self.overlay = overlay

        audio.onLevel = { [weak self] level in self?.state.meter.add(level) }
        hotkey.onPasteLast = { [weak self] in self?.pasteLast() }
        state.retry = { [weak self] in self?.retry($0) }
        state.discard = { [weak self] in self?.discard($0) }
        Task { [weak self] in
            do {
                if let item = try await RecoveryStore.shared.load(),
                   let self, !self.state.retries.contains(where: { $0.cloud }) {
                    self.state.retries.append(item)
                }
            } catch { self?.state.recoveryWarning = "Couldn’t open the encrypted retry." }
        }
        hotkey.onKeyDown = { [weak self] in self?.handleKeyDown() }
        hotkey.onKeyUp = { [weak self] in self?.handleKeyUp() }
        hotkey.onCommand = { [weak self] in self?.toggleCommand() }
        hotkey.onCancel = { [weak self] in self?.cancel() }
    }

    // MARK: Hotkey

    func registerHotkey() {
        let s = settings.settings
        state.applied = s
        hotkey.pushToTalk = s.pushToTalk
        _ = hotkey.enableCommands(false)
        _ = hotkey.enablePasteLast(false)
        register(s.hotkey)
        if !hotkey.enablePasteLast(s.pasteLastShortcut) {
            notify("Paste shortcut unavailable", "Option-Shift-Q is already in use.")
        }
        if !hotkey.enableCommands(s.voiceCommands) {
            notify("Command shortcut unavailable", "⌥W is in use. Choose another dictation shortcut or free ⌥W.")
        }
    }

    /// Keep a take on one model, one hotkey mode and one destination until
    /// output is settled. Saving a vocabulary edit shouldn't reload Whisper.
    func applySettings() {
        guard !pendingPermission, state.recordingState != .listening, state.recordingState != .transcribing else {
            pendingSettings = true
            return
        }
        pendingSettings = false
        let previous = state.applied
        let current = settings.settings
        if previous.hotkey != current.hotkey || previous.pushToTalk != current.pushToTalk ||
            previous.voiceCommands != current.voiceCommands || previous.pasteLastShortcut != current.pasteLastShortcut {
            registerHotkey()
        } else { state.applied = current }
        if !state.modelLoaded || current.model.isCloud || previous.modelId != current.modelId
            || previous.useGPU != current.useGPU {
            loadModel()
        } else {
            armIdleTimer()
        }
    }

    private func toggleCommand() {
        switch state.recordingState {
        case .listening where state.commandMode: stopAndTranscribe()
        case .idle, .copied, .cancelled, .failed, .loadingModel: startListening(command: true)
        case .noModel: NotificationCenter.default.post(name: .talktyOpenSettings, object: nil)
        default: break
        }
    }
    private func register(_ config: HotkeyConfig) {
        state.hotkeyDisplay = config.displayString
        guard !hotkey.registerToggle(config) else { return }
        Log.warning("Failed to register hotkey \(config.displayString)")
        // The app lives in the menu bar; a log line alone leaves the user pressing a dead key.
        notify("Shortcut unavailable",
               "\(config.displayString) is taken by another app. Pick a different shortcut in Settings.")
    }

    // MARK: Hotkey edges (toggle vs push-to-talk)

    private func handleKeyDown() {
        guard !(state.commandMode && state.recordingState == .listening) else { return }
        if state.applied.pushToTalk { pttStart() } else { toggle() }
    }
    private func handleKeyUp() {
        if state.applied.pushToTalk { pttStop() }
    }
    /// Push-to-talk: pressing the hotkey starts recording.
    private func pttStart() {
        switch state.recordingState {
        case .idle, .copied, .cancelled, .failed, .loadingModel: startListening()
        case .noModel: NotificationCenter.default.post(name: .talktyOpenSettings, object: nil)
        default: break
        }
    }
    /// Push-to-talk: releasing the hotkey stops + transcribes.
    private func pttStop() {
        if pendingPermission && !state.commandMode {
            pendingPermission = false
            if pendingSettings { applySettings() }
        }
        if state.recordingState == .listening && !state.commandMode { stopAndTranscribe() }
    }

    // MARK: Model

    func loadModel() {
        cancelPendingReset()
        overlay.hide()
        stopIdleTimer()
        modelGeneration &+= 1
        let generation = modelGeneration
        state.modelLoaded = false
        unloadedForIdle = false
        state.sleeping = false
        state.preparing = false
        state.preparationTime = nil
        let spec = settings.settings.model
        if !spec.isCloud {
            cloudExpiry?.cancel()
            cloudExpiry = nil
        } else if cloudExpiry == nil {
            cloudExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(90)) } catch { return }
                guard let self, self.state.applied.model.isCloud else { return }
                self.cloudExpiry = nil
                self.enqueueUnload()
            }
        }
        guard spec.isDownloaded, spec.id != "cloud-qwen3-asr" else {
            Log.warning("Load model: \(spec.id) not downloaded")
            state.recordingState = .noModel
            state.modelLoaded = false
            state.statusText = "Choose a model"
            enqueueUnload()
            return
        }
        state.recordingState = .loadingModel
        state.preparing = true
        let started = ProcessInfo.processInfo.systemUptime
        state.statusText = spec.isCloud ? "Checking cloud key…" : "Loading model…"
        let useGPU = settings.settings.useGPU
        let transcription = self.transcription
        Log.info("Load model: \(spec.id) (gpu=\(useGPU))…")
        let previous = modelWork
        let work = Task.detached(priority: .userInitiated) {
            _ = await previous?.value
            let t0 = Date()
            let ok = transcription.loadModel(spec, useGPU: useGPU)
            let dt = -t0.timeIntervalSinceNow
            Log.info("Load model: \(ok ? "ready" : "FAILED") in \(String(format: "%.2f", dt))s (incl. warmup)")
            return ok
        }
        modelWork = work
        Task { [weak self] in
            let ok = await work.value
            guard let self, self.modelGeneration == generation else { return }
            self.state.preparationTime = ProcessInfo.processInfo.systemUptime - started
            self.state.modelLoaded = ok
            self.state.preparing = false
            // The mic and decoder own the state once recording has started.
            guard self.state.recordingState == .loadingModel else { return }
            self.state.recordingState = ok ? .idle : .noModel
            self.state.statusText = ok ? "Ready"
                : (spec.isCloud ? "Add OpenRouter API key in Settings" : "Model failed to load")
            if ok { self.armIdleTimer() }
        }
    }

    private func enqueueUnload() {
        let previous = modelWork
        let transcription = self.transcription
        modelWork = Task.detached(priority: .utility) {
            _ = await previous?.value
            transcription.unload()
            return true
        }
    }

    // MARK: Idle eviction

    private func armIdleTimer() {
        stopIdleTimer()
        let s = settings.settings
        guard s.unloadModelWhenIdle, !s.model.isCloud, state.modelLoaded else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: Constants.modelIdleUnload, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.idleTimerFired() }
        }
        idleTimer?.tolerance = 30
    }
    private func stopIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = nil
    }
    private func idleTimerFired() {
        idleTimer = nil
        switch state.recordingState {
        case .idle, .copied, .cancelled, .failed: break
        default: armIdleTimer(); return   // mid-take or loading: try again later
        }
        guard settings.settings.unloadModelWhenIdle, !unloadedForIdle, transcription.isModelLoaded else { return }
        unloadedForIdle = true
        state.sleeping = true
        Log.info("Idle: no take for \(Int(Constants.modelIdleUnload)) s, freeing the model's memory (reloads on next take)")
        enqueueUnload()
    }

    /// Kick off the reload the moment a recording starts, so it runs while the user
    /// is speaking. `stopAndTranscribe` awaits it before decoding.
    private func startIdleReloadIfNeeded() {
        guard unloadedForIdle else { return }
        loadModel()
    }

    // MARK: Toggle / record

    func toggle() {
        Log.debug("Hotkey toggle (state=\(state.recordingState))")
        switch state.recordingState {
        case .listening: stopAndTranscribe()
        case .idle, .copied, .cancelled, .failed, .loadingModel: startListening()
        case .noModel:
            Log.info("Toggle ignored: no model loaded → opening Settings")
            NotificationCenter.default.post(name: .talktyOpenSettings, object: nil)
        default: Log.debug("Toggle ignored in state=\(state.recordingState)")
        }
    }

    private func startListening(command: Bool = false) {
        guard !pendingPermission else { return }
        guard state.modelLoaded || state.preparing else {
            Log.info("Start blocked: model not loaded → opening Settings")
            NotificationCenter.default.post(name: .talktyOpenSettings, object: nil)
            return
        }
        Log.info("▶ Dictation start requested")
        pendingPermission = true
        state.commandMode = command
        takeID &+= 1
        let id = takeID
        PermissionsService.requestMicrophone { [weak self] granted in
            guard let self, self.pendingPermission, self.takeID == id else { return }
            self.pendingPermission = false
            guard granted else {
                Log.warning("Microphone permission denied")
                self.notify("Microphone access needed", "Enable it in System Settings → Privacy → Microphone.")
                PermissionsService.openMicrophoneSettings()
                if self.pendingSettings { self.applySettings() }
                return
            }
            Log.debug("Microphone permission granted")
            self.beginCapture()
        }
    }

    private func beginCapture() {
        state.stopMicTest?()
        cancelPendingReset()   // a prior take's reset must not tear down this one
        stopIdleTimer()
        continuesPreviousTake = lastPasteAt.map {
            Date().timeIntervalSince($0) < Constants.takeContinuationWindow
        } ?? false
        let s = Spelling.applying(history.learned, to: state.applied)
        takeSettings = s
        retryID = nil
        pasteTarget = nil
        takeDestination = state.commandMode ? nil : state.destination
        let deviceID = s.selectedMicrophoneId.flatMap { AudioDevices.device(forUID: $0)?.id }
        if s.selectedMicrophoneId != nil && deviceID == nil {
            overlay.show(state: state)
            fail("Mic disconnected")
            return
        }
        if s.duckVolumeWhileRecording {
            ducking.duck(to: s.volumeDuckLevel)
        }
        if s.soundFeedback { Sounds.start() }
        Log.info("Capture: mic=\(s.selectedMicrophoneId ?? "system default") "
            + "duck=\(s.duckVolumeWhileRecording ? "\(Int((s.volumeDuckLevel * 100).rounded()))%" : "off")")
        do {
            try audio.start(deviceID: deviceID)
        } catch {
            Log.error("Failed to start capture: \(error)")
            if s.duckVolumeWhileRecording { ducking.restore() }
            notify("Couldn't start recording", "\(error.localizedDescription)")
            overlay.show(state: state)
            fail("Microphone unavailable")
            return
        }
        startIdleReloadIfNeeded()
        if s.model.isCloud ? s.earlyCloudTranscription : s.fasterFinish {
            let scheduler = EarlyTranscription(service: transcription, settings: s)
            early = scheduler
            polling = Task { [audio, modelWork] in
                if let modelWork, !(await modelWork.value) { return }
                await scheduler.monitor(audio)
            }
        }
        // Prompting is per-take: every recording starts with it OFF; the user toggles
        // the overlay sparkle on during the take if they want a refined agent prompt.
        state.promptingMode = false
        state.recordingState = .listening
        state.statusText = "Listening…"
        state.meter.reset()
        state.elapsed = 0
        startedAt = Date()
        hotkey.registerCancel()
        overlay.show(state: state)
        startTimer()
    }

    private func stopAndTranscribe() {
        stoppedAt = ProcessInfo.processInfo.systemUptime
        Log.info("■ Stop requested after \(String(format: "%.1f", state.elapsed))s")
        stopTimer()
        polling?.cancel()
        polling = nil
        let scheduler = early
        early = nil
        let target = NSWorkspace.shared.frontmostApplication
        let foregroundApp = target?.localizedName
        let targetPID = target?.processIdentifier
        let take = audio.stop()   // cheap: raw buffer handoff, no resample/trim
        if takeSettings.duckVolumeWhileRecording {
            ducking.restore()
        }
        state.recordingState = .transcribing
        state.statusText = "Transcribing…"
        state.meter.reset()
        if !state.commandMode && takeDestination == nil && (takeSettings.autoPaste || takeSettings.copyToClipboard) {
            autoPaste.flushPendingRestore()
            pasteTarget = PasteTarget.capture(pid: targetPID, window: takeSettings.autoPaste)
        }
        // ESC stays armed through transcription and Prompting: it discards the output.

        let id = takeID
        let settingsSnapshot = takeSettings
        let transcription = self.transcription
        let promptRefiner = self.promptRefiner
        let promptMode = !state.commandMode && state.promptingMode   // captured for THIS take
        let reload = modelWork
        // Resample + trim + whisper all run off the main actor; only finish() hops back.
        transcribeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }   // rebind: a weak `var` capture is a Swift 6 error in a @Sendable closure

            // A muted or disconnected input delivers exact zeros. Don't feed whisper a
            // silent clip (it hallucinates); quiet nonzero audio still goes through.
            if take.isEmpty || take.isDigitalSilence {
                await scheduler?.cancel()
                await MainActor.run { self.finish(.failure("No audio detected. Is the mic muted?"), raw: nil, id: id) }
                return
            }
            let samples = AudioCaptureService.finalize(take)

            guard !Task.isCancelled else { return }
            if let reload, !(await reload.value) {
                await scheduler?.cancel()
                await self.recover(samples, id: id, message: "Model unavailable")
                return
            }
            let prepared = await scheduler?.complete(final: samples)
            guard !Task.isCancelled else { return }
            let result: TranscriptionResult
            if let prepared { result = prepared }
            else { result = await transcription.transcribe(samples: samples, settings: settingsSnapshot) }
            guard !Task.isCancelled else { return }

            if !result.wasCancelled && (!result.success || result.text.isEmpty || take.hasGap ||
                (!settingsSnapshot.model.isCloud && samples.count >= 240_000 && result.text.count <= 15)) {
                let reason = take.hasGap ? "Audio interrupted" : (result.errorMessage ??
                    (result.text.isEmpty ? "No speech detected" : "Check short result"))
                await self.recover(samples, id: id, message: reason, partial: result)
                return
            }
            // Prompting: expand the dictation into a structured coding-agent prompt.
            // Fails safe: any miss keeps the raw transcription, never lost.
            var finalResult = result
            var raw: String? = nil
            if promptMode, result.success, !result.text.isEmpty {
                if promptRefiner.isConfigured {
                    await MainActor.run { if self.takeID == id { self.state.statusText = "Refining prompt…" } }
                    let refined = await promptRefiner.refine(result.text, primaryModel: settingsSnapshot.promptingModelId)
                    guard !Task.isCancelled else { return }
                    if let refined, !refined.isEmpty {
                        Log.info("Prompt mode: expanded \(result.text.count) → \(refined.count) chars")
                        finalResult = TranscriptionResult(text: refined, duration: result.duration)
                        finalResult.original = result.original
                        finalResult.reused = result.reused
                        finalResult.retried = result.retried
                        raw = result.text
                    } else {
                        Log.warning("Prompt refinement returned nothing, using raw transcription")
                        let reason = promptRefiner.lastError ?? "Prompting failed"
                        await MainActor.run {
                            guard self.takeID == id else { return }
                            self.notify("Prompting fell back to plain text", "\(reason) Using the original dictation.")
                        }
                    }
                } else {
                    Log.warning("Prompt mode on but no OpenRouter key, skipping refinement")
                    await MainActor.run {
                        guard self.takeID == id else { return }
                        self.notify("Prompting needs a key",
                                    "Add your OpenRouter API key in Settings to use Prompting.")
                    }
                }
            }
            await self.deliver(finalResult, raw: raw, id: id, foregroundApp: foregroundApp)
        }
    }

    private func deliver(_ result: TranscriptionResult, raw: String?, id: Int, foregroundApp: String?) async {
        guard takeID == id, !Task.isCancelled else { return }
        guard result.success, !result.text.isEmpty, !result.wasCancelled else {
            finish(result, raw: raw, id: id)
            return
        }
        stopToText = ProcessInfo.processInfo.systemUptime - stoppedAt
        if state.commandMode || takeDestination != nil {
            // Commit point. An external action cannot be undone by Esc.
            hotkey.unregisterCancel()
            lastPasteAt = nil
            recordHistory(result, raw: raw)
            let ok: Bool
            let message: String
            if state.commandMode {
                state.statusText = "Sending command…"
                (ok, message) = await VoiceCommand.send(result.text, foregroundApp: foregroundApp)
            } else if let destination = takeDestination {
                state.statusText = "Adding to draft…"
                do {
                    ok = try await DraftOutbox.shared.stage(DraftSubmission(destination: destination, text: result.text))
                    message = ok ? "Added to ADE draft" : "Saved for ADE retry"
                } catch {
                    ok = false
                    message = "Draft save failed. Check History."
                }
            } else { return }
            guard takeID == id else { return }
            transcribeTask = nil
            if ok {
                settle(.copied, message)
                if takeSettings.soundFeedback { Sounds.done() }
            } else { fail(message) }
            return
        }
        if takeSettings.copyToClipboard && !takeSettings.autoPaste && pasteTarget?.clipboardUnchanged == false {
            recordHistory(result, raw: raw)
            hotkey.unregisterCancel()
            transcribeTask = nil
            Log.info("Copy skipped: clipboard changed during recognition")
            fail("Clipboard changed. Check History.")
            return
        }
        if takeSettings.autoPaste {
            // Let Esc and the UI stay responsive while the user releases the
            // shortcut. A late reply must not paste into a different app.
            let ready = await autoPaste.waitForPaste()
            guard takeID == id, !Task.isCancelled else { return }
            let reason: AutoPasteService.SkipReason?
            if let pasteTarget { reason = pasteTarget.skipReason(modifiersReleased: ready) }
            else { reason = .noTarget }
            if let reason {
                hotkey.unregisterCancel()
                transcribeTask = nil
                lastPasteAt = nil
                recordHistory(result, raw: raw)
                let copied = takeSettings.copyToClipboard && pasteTarget?.clipboardUnchanged == true && clipboard.setText(result.text)
                Log.info("Auto-paste skipped: \(reason.rawValue). Output: \(copied ? "clipboard" : "history")")
                if reason == .ownWindow {
                    settle(.copied, copied ? "Copied" : "Saved to History")
                } else {
                    fail(reason.rawValue + (copied ? "\nCopied. Press ⌘V" : "\nCheck History"))
                }
                return
            }
        }
        finish(result, raw: raw, id: id)
    }

    private func recordHistory(_ result: TranscriptionResult, raw: String?) {
        state.lastText = result.text
        var entry = HistoryEntry(text: result.text, durationSeconds: result.duration, rawTranscription: raw)
        entry.original = result.original == result.text ? nil : result.original
        entry.modelName = takeSettings.model.displayName
        entry.stopToText = stopToText
        entry.reused = result.reused
        entry.retried = result.retried
        entry.recovered = retryID != nil
        if let retryID, let item = state.retries.first(where: { $0.id == retryID }) {
            history.add(entry) { [weak self] saved in
                // Keep the only recording if the history write failed.
                if saved { self?.discard(item) }
            }
        } else { history.add(entry) }
        Log.info("Stop to text: \(Int(stopToText * 1000)) ms")
    }

    private func finish(_ result: TranscriptionResult, raw: String?, id: Int) {
        guard id == takeID else {
            Log.debug("Stale take #\(id) finished after cancel, output dropped")
            return
        }
        transcribeTask = nil
        hotkey.unregisterCancel()
        if result.wasCancelled {
            settle(.cancelled, "Cancelled")
            return
        }
        guard result.success, !result.text.isEmpty else {
            fail(result.errorMessage ?? "No speech detected")
            return
        }
        let text = result.text
        recordHistory(result, raw: raw)
        let s = takeSettings
        Log.info("Result: \(text.count) chars in \(String(format: "%.2f", result.duration))s")

        var clipboardOK = true
        var output = s.copyToClipboard ? "Copied" : "Saved to History"
        if s.copyToClipboard && (!s.autoPaste || AutoPasteService.method == .type) {
            clipboardOK = clipboard.setText(text)
            Log.debug("Clipboard set (\(text.count) chars): \(clipboardOK)")
        }
        if s.autoPaste {
            // Continuous dictation: separate this take from the previous one. Only the
            // pasted text gets the space; the clipboard keeps the clean transcription.
            continuesPreviousTake = continuesPreviousTake && pasteTarget?.sameWindow(as: lastTarget) == true
            let pasteText = continuesPreviousTake ? " " + text : text
            switch autoPaste.insert(pasteText, keepOnClipboard: s.copyToClipboard ? text : nil) {
            case .pasted:
                lastPasteAt = Date()
                lastTarget = pasteTarget
                output = "Pasted"
                clipboardOK = true   // the paste path wrote the pasteboard itself
                Log.info("Auto-paste: inserted \(pasteText.count) chars at cursor"
                    + (continuesPreviousTake ? " (continuation)" : ""))
            case .needsPermission:
                lastPasteAt = nil
                let copied = clipboard.setText(text)
                Log.warning("Auto-paste needs Accessibility. Fallback: \(copied ? "clipboard" : "History")")
                fail(copied ? "Allow Accessibility\nCopied. Press ⌘V" : "Allow Accessibility\nCheck History")
                if copied { remindAccessibilityOnce() }
                return
            case .failed:
                clipboardOK = clipboard.setText(text)
                output = "Copied"
                Log.error("Auto-paste: insert failed, text on clipboard")
                notify("Auto-paste failed", clipboardOK ? "Your text is on the clipboard. Press ⌘V to paste."
                                                       : "Your text is saved in History.")
            }
        }
        if !clipboardOK {
            // The text is safe in History; say so instead of claiming "Copied".
            fail("Clipboard unavailable, saved to History")
            return
        }
        settle(.copied, output)
        if s.soundFeedback { Sounds.done() }
        if s.showNotification { notify("Transcribed", text) }
    }

    /// Recording or delivery failed. The pill shows the reason a bit longer.
    private func fail(_ message: String) {
        Log.info("Take did not complete")
        state.recordingState = .failed
        state.statusText = message
        if settings.settings.soundFeedback { Sounds.cancel() }
        resetSoon(after: Constants.failureResetDelay)
        if pendingSettings { applySettings() } else { armIdleTimer() }
    }

    private func settle(_ newState: RecordingState, _ status: String) {
        state.recordingState = newState
        state.statusText = status
        resetSoon(after: state.commandMode ? 4 : Constants.statusResetDelay)
        if pendingSettings { applySettings() } else { armIdleTimer() }
    }

    /// ESC. While recording: drop the audio. While transcribing or Prompting: abort the
    /// engine / request and discard whatever result still arrives.
    func cancel() {
        switch state.recordingState {
        case .listening:
            Log.info("✕ Dictation cancelled (ESC)")
            stopTimer()
            polling?.cancel()
            polling = nil
            if let early { Task { await early.cancel() } }
            early = nil
            audio.cancel()
            if takeSettings.duckVolumeWhileRecording {
                ducking.restore()
            }
        case .transcribing:
            Log.info("✕ Transcription cancelled (ESC), output discarded")
            takeID &+= 1
            transcribeTask?.cancel()
            transcribeTask = nil
        default:
            return
        }
        hotkey.unregisterCancel()
        if settings.settings.soundFeedback { Sounds.cancel() }
        settle(.cancelled, "Cancelled")
    }

    var pendingRecoveryWrite: Task<Void, Never>? { recoveryWrite }

    func shutdown() {
        cloudExpiry?.cancel()
        polling?.cancel()
        transcribeTask?.cancel()
        audio.cancel()
        autoPaste.flushPendingRestore()
        ducking.restoreImmediately()
        hotkey.unregisterToggle()
        hotkey.unregisterCancel()
        _ = hotkey.enableCommands(false)
        _ = hotkey.enablePasteLast(false)
        transcription.unload()
    }

    // MARK: Timer + reset

    private func startTimer() {
        timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let startedAt = self.startedAt else { return }
                let seconds = floor(Date().timeIntervalSince(startedAt))
                if self.state.elapsed != seconds { self.state.elapsed = seconds }
                self.overlay.followFocus()
            }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }
    private func stopTimer() { timer?.invalidate(); timer = nil }

    /// Cancel a queued reset so a finished take's teardown can't hide the overlay or
    /// clobber the status of a new take started within the reset delay.
    private func cancelPendingReset() {
        resetWork?.cancel()
        resetWork = nil
    }

    private func resetSoon(after delay: TimeInterval = Constants.statusResetDelay) {
        cancelPendingReset()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.resetWork = nil
            // A new take started during the delay: leave it alone entirely.
            switch self.state.recordingState {
            case .listening, .transcribing: return
            default: break
            }
            self.overlay.hide()
            self.state.recordingState = self.state.preparing ? .loadingModel : (self.state.modelLoaded ? .idle : .noModel)
            self.state.statusText = self.state.preparing ? "Loading…" : (self.state.modelLoaded ? "Ready" : "No model")
            self.state.meter.reset()
        }
        resetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func notify(_ title: String, _ body: String) {
        Notifications.show(title: title, body: body)
    }

    // MARK: Auto-paste permission

    /// If auto-paste is enabled without Accessibility, surface the system prompt
    /// (with its "Open System Settings" button) at launch and when settings are applied.
    func ensureAutoPastePermission() {
        guard autoPaste.needsPermission(for: settings.settings)
            || (settings.settings.pasteLastShortcut && !autoPaste.hasAccessibility) else { return }
        Log.info("Auto-paste enabled without Accessibility, prompting")
        PermissionsService.requestAccessibility()
    }

    /// One-time gentle nudge at paste time if Accessibility still isn't granted; the
    /// text is already on the clipboard, so ⌘V works as a fallback.
    private func remindAccessibilityOnce() {
        guard !settings.settings.hints.hasSeenAutoPasteHint else { return }
        settings.update { $0.hints.hasSeenAutoPasteHint = true }
        notify("Auto-paste needs Accessibility",
               "Enable Talkty in System Settings → Privacy & Security → Accessibility. Your text is on the clipboard, press ⌘V.")
        PermissionsService.openAccessibilitySettings()
    }
}

extension Notification.Name {
    static let talktyOpenSettings = Notification.Name("talktyOpenSettings")
    static let talktyShowOnboarding = Notification.Name("talktyShowOnboarding")
}

extension DictationController {
    private func recover(_ samples: [Float], id: Int, message: String, partial: TranscriptionResult? = nil) {
        guard id == takeID, !Task.isCancelled else { return }
        transcribeTask = nil
        hotkey.unregisterCancel()
        lastPasteAt = nil
        if let partial, partial.success, !partial.text.isEmpty {
            stopToText = ProcessInfo.processInfo.systemUptime - stoppedAt
            recordHistory(partial, raw: nil)
        }
        let item = RetryTake(samples: samples, modelID: takeSettings.modelId)
        state.retries.removeAll { $0.cloud == item.cloud }
        state.retries.insert(item, at: 0)
        if item.cloud {
            queueRecovery { try await RecoveryStore.shared.save(item) }
        }
        Log.warning("Recording retained for manual retry: \(message)")
        fail("Check To retry\n\(message)")
    }

    private func queueRecovery(_ action: @Sendable @escaping () async throws -> Void) {
        let previous = recoveryWrite
        recoveryWrite = Task { [weak self] in
            await previous?.value
            do {
                try await action()
                self?.state.recoveryWarning = nil
            } catch {
                self?.state.recoveryWarning = "Couldn’t update the encrypted retry on disk."
            }
        }
    }

    private func discard(_ item: RetryTake) {
        state.retries.removeAll { $0.id == item.id }
        if item.cloud { queueRecovery { try await RecoveryStore.shared.discard(id: item.id) } }
    }

    /// Manual retry has no delivery path, even when paste, drafts or voice
    /// commands are enabled. Cancellation and failures keep the same clip.
    private func retry(_ item: RetryTake) {
        guard !state.busy, !pendingPermission, state.modelLoaded, item.permits(state.applied.model),
              state.retries.contains(where: { $0.id == item.id }) else { return }
        cancelPendingReset()
        stopIdleTimer()
        startIdleReloadIfNeeded()
        takeID &+= 1
        let id = takeID
        retryID = item.id
        takeSettings = Spelling.applying(history.learned, to: state.applied)
        state.promptingMode = false
        state.commandMode = false
        state.recordingState = .transcribing
        state.statusText = "Retrying…"
        stoppedAt = ProcessInfo.processInfo.systemUptime
        hotkey.registerCancel()
        overlay.show(state: state)
        transcribeTask = Task { [weak self, modelWork, transcription, takeSettings] in
            let ready = await modelWork?.value ?? false
            guard !Task.isCancelled else { return }
            let result = ready ? await transcription.transcribe(samples: item.samples, settings: takeSettings)
                               : TranscriptionResult.failure("Model unavailable")
            guard let self, self.takeID == id, !Task.isCancelled else { return }
            self.hotkey.unregisterCancel()
            self.transcribeTask = nil
            guard result.success, !result.text.isEmpty else {
                self.fail(result.errorMessage ?? "No speech detected")
                return
            }
            self.stopToText = ProcessInfo.processInfo.systemUptime - self.stoppedAt
            self.recordHistory(result, raw: nil)
            self.settle(.copied, "Saved to History")
        }
    }

    private func pasteLast() {
        guard !state.busy, !pendingPermission, let text = history.entries.first?.text,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let target = PasteTarget.capture(pid: pid)
        let id = takeID
        Task { [weak self] in
            guard let self, await self.autoPaste.waitForPaste(), self.takeID == id, !self.state.busy,
                  target.skipReason(modifiersReleased: true) == nil, self.history.entries.first?.text == text else { return }
            if self.autoPaste.insert(text, keepOnClipboard: self.state.applied.copyToClipboard ? text : nil) != .pasted {
                self.notify("Couldn’t paste", "Check Accessibility or copy the text from History.")
            }
        }
    }
}

/// Window numbers and bounds suffice. Never read the destination's text.
@MainActor
struct PasteTarget {
    let pid: pid_t?
    let window: CGWindowID?
    let generation: Int

    static func frontWindow(_ pid: pid_t) -> (CGWindowID, CGRect)? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                      kCGNullWindowID) as? [[String: Any]] else { return nil }
        for item in windows where item[kCGWindowOwnerPID as String] as? pid_t == pid
            && item[kCGWindowLayer as String] as? Int == 0 {
            guard let id = item[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty else { continue }
            return (id, rect)
        }
        return nil
    }

    static func capture(pid: pid_t?, window: Bool = true) -> PasteTarget {
        PasteTarget(pid: pid, window: window ? pid.flatMap { frontWindow($0)?.0 } : nil,
                    generation: NSPasteboard.general.changeCount)
    }

    var clipboardUnchanged: Bool { generation == NSPasteboard.general.changeCount }
    func sameWindow(as other: PasteTarget?) -> Bool { pid == other?.pid && window == other?.window }
    func skipReason(modifiersReleased: Bool) -> AutoPasteService.SkipReason? {
        let current = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return AutoPasteService.skipReason(modifiersReleased: modifiersReleased, clipboardUnchanged: clipboardUnchanged,
            pid: pid, currentPID: current, ownPID: getpid(), window: window, currentWindow: current.flatMap { Self.frontWindow($0)?.0 })
    }
}
