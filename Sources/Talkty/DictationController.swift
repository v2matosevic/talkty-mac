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

    /// Bumped on every start and every cancel. A finishing take carries the id it
    /// started with; a mismatch means it was cancelled and its output is dropped.
    private var takeID = 0
    private var transcribeTask: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var activeTake: RetryRecording?
    private var retrying = false
    private var recordingSettings: AppSettings?
    private var deliverySettings: AppSettings?
    private var targetPID: pid_t?
    private var clipboardRevision = 0
    private var stopTime: TimeInterval = 0
    private var waitingForMic = false

    /// Idle model eviction (see `Constants.modelIdleUnload`).
    private var idleTimer: Timer?
    private var unloadedForIdle = false
    private var reloadTask: Task<Bool, Never>?
    private var modelWork: Task<Void, Never>?
    private var loadAfterTake = false

    init(state: AppState, settings: SettingsStore, history: HistoryStore, overlay: OverlayController) {
        self.state = state
        self.settings = settings
        self.history = history
        self.overlay = overlay

        audio.onLevel = { [weak self] level in self?.state.audioLevel = level }
        hotkey.onKeyDown = { [weak self] in self?.handleKeyDown() }
        hotkey.onKeyUp = { [weak self] in self?.handleKeyUp() }
        hotkey.onCancel = { [weak self] in self?.cancel() }
        state.onRetry = { [weak self] in self?.retry() }
    }

    // MARK: Hotkey

    func registerHotkey() {
        hotkey.pushToTalk = settings.settings.pushToTalk
        register(settings.settings.hotkey)
    }
    func updateHotkey(_ config: HotkeyConfig) {
        settings.update { $0.hotkey = config }
        hotkey.pushToTalk = settings.settings.pushToTalk
        register(config)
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
        if settings.settings.pushToTalk { pttStart() } else { toggle() }
    }
    private func handleKeyUp() {
        if settings.settings.pushToTalk { pttStop() }
    }
    /// Push-to-talk: pressing the hotkey starts recording.
    private func pttStart() {
        switch state.recordingState {
        case .idle, .copied, .cancelled, .failed: startListening()
        case .noModel: NotificationCenter.default.post(name: .talktyOpenSettings, object: nil)
        default: break
        }
    }
    /// Push-to-talk: releasing the hotkey stops + transcribes.
    private func pttStop() {
        waitingForMic = false
        if state.recordingState == .listening { stopAndTranscribe() }
    }

    // MARK: Model

    func loadModel() {
        if state.recordingState == .listening || state.recordingState == .transcribing {
            loadAfterTake = true
            return
        }
        loadAfterTake = false
        waitingForMic = false
        cancelPendingReset()
        stopIdleTimer()
        modelWork?.cancel()
        let previousWork = modelWork
        let previousReload = reloadTask
        unloadedForIdle = false
        reloadTask = nil
        let spec = settings.settings.model
        guard spec.isDownloaded else {
            Log.warning("Load model: \(spec.id) not downloaded")
            state.recordingState = .noModel
            state.modelLoaded = false
            state.statusText = "No model"
            return
        }
        state.recordingState = .loadingModel
        state.statusText = spec.isCloud ? "Checking cloud key…" : "Loading model…"
        let useGPU = settings.settings.useGPU
        let transcription = self.transcription
        Log.info("Load model: \(spec.id) (gpu=\(useGPU))…")
        modelWork = Task.detached(priority: .userInitiated) { [weak self] in
            await previousWork?.value
            _ = await previousReload?.value
            guard !Task.isCancelled else { return }
            let t0 = Date()
            let ok = transcription.loadModel(spec, useGPU: useGPU)
            let dt = -t0.timeIntervalSinceNow
            Log.info("Load model: \(ok ? "ready" : "FAILED") in \(String(format: "%.2f", dt))s (incl. warmup)")
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.state.modelLoaded = ok
                self.state.recordingState = ok ? .idle : .noModel
                self.state.statusText = ok ? "Ready"
                    : (spec.isCloud ? "Add OpenRouter API key in Settings" : "Model failed to load")
                if ok { self.armIdleTimer() }
            }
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
        // Never block the UI waiting for the native decoder lock.
        guard settings.settings.unloadModelWhenIdle, !unloadedForIdle, state.modelLoaded else { return }
        unloadedForIdle = true
        let transcription = self.transcription
        Log.info("Idle: no take for \(Int(Constants.modelIdleUnload)) s, freeing the model's memory (reloads on next take)")
        modelWork = Task.detached(priority: .utility) { transcription.unload() }
    }

    /// Kick off the reload the moment a recording starts, so it runs while the user
    /// is speaking. `stopAndTranscribe` awaits it before decoding.
    private func startIdleReloadIfNeeded() {
        guard unloadedForIdle, reloadTask == nil else { return }
        let spec = settings.settings.model
        let useGPU = settings.settings.useGPU
        let transcription = self.transcription
        Log.info("Idle reload: \(spec.id) loading while you speak")
        let eviction = modelWork
        reloadTask = Task.detached(priority: .userInitiated) {
            await eviction?.value
            let t0 = Date()
            let ok = transcription.loadModel(spec, useGPU: useGPU)
            Log.info("Idle reload: \(ok ? "ready" : "FAILED") in \(String(format: "%.2f", -t0.timeIntervalSinceNow))s")
            return ok
        }
    }

    // MARK: Toggle / record

    func toggle() {
        Log.debug("Hotkey toggle (state=\(state.recordingState))")
        switch state.recordingState {
        case .listening: stopAndTranscribe()
        case .idle, .copied, .cancelled, .failed: startListening()
        case .noModel:
            Log.info("Toggle ignored: no model loaded → opening Settings")
            NotificationCenter.default.post(name: .talktyOpenSettings, object: nil)
        default: Log.debug("Toggle ignored in state=\(state.recordingState)")
        }
    }

    private func startListening() {
        guard state.modelLoaded else {
            Log.info("Start blocked: model not loaded → opening Settings")
            NotificationCenter.default.post(name: .talktyOpenSettings, object: nil)
            return
        }
        guard !waitingForMic else { return }
        waitingForMic = true
        Log.info("▶ Dictation start requested")
        PermissionsService.requestMicrophone { [weak self] granted in
            guard let self, self.waitingForMic else { return }
            self.waitingForMic = false
            guard granted else {
                Log.warning("Microphone permission denied")
                self.notify("Microphone access needed", "Enable it in System Settings → Privacy → Microphone.")
                PermissionsService.openMicrophoneSettings()
                return
            }
            Log.debug("Microphone permission granted")
            self.beginCapture()
        }
    }

    private func beginCapture() {
        cancelPendingReset()   // a prior take's reset must not tear down this one
        stopIdleTimer()
        continuesPreviousTake = lastPasteAt.map {
            Date().timeIntervalSince($0) < Constants.takeContinuationWindow
        } ?? false
        let s = settings.settings
        let requested = ProcessInfo.processInfo.systemUptime
        let deviceID = s.selectedMicrophoneId.flatMap { AudioDevices.device(forUID: $0)?.id }
        do {
            try audio.start(deviceID: deviceID)
        } catch {
            Log.error("Failed to start capture: \(error)")
            notify("Couldn't start recording", "\(error.localizedDescription)")
            armIdleTimer()
            return
        }
        recordingSettings = s
        Log.info("Recorder ready in \(Int(1000 * (ProcessInfo.processInfo.systemUptime - requested)))ms")
        if s.duckVolumeWhileRecording { ducking.duck(to: s.volumeDuckLevel) }
        if s.soundFeedback { Sounds.start() }
        takeID &+= 1
        startIdleReloadIfNeeded()
        // Prompting is per-take: every recording starts with it OFF; the user toggles
        // the overlay sparkle on during the take if they want a refined agent prompt.
        state.promptingMode = false
        state.recordingState = .listening
        state.statusText = "Listening…"
        state.elapsed = 0
        startedAt = Date()
        hotkey.registerCancel()
        overlay.show(state: state)
        startTimer()
    }

    private func stopAndTranscribe() {
        let stopped = ProcessInfo.processInfo.systemUptime
        let take = audio.stop()
        Log.info("■ Stop requested after \(String(format: "%.1f", state.elapsed))s")
        stopTimer()
        let snapshot = recordingSettings ?? settings.settings
        recordingSettings = nil
        if snapshot.duckVolumeWhileRecording { ducking.restore() }
        recognize(take, settingsSnapshot: snapshot, retry: false, stopped: stopped)
    }

    private func retry() {
        guard state.canRetry, !waitingForMic, let saved = state.retryRecording else { return }
        let snapshot = settings.settings
        guard saved.permits(snapshot.model) else {
            state.statusText = "Choose a local model or the original cloud model"
            notify("Retry unavailable", "Choose a local model or the model used for that recording.")
            return
        }
        cancelPendingReset()
        stopIdleTimer()
        takeID &+= 1
        startIdleReloadIfNeeded()
        state.promptingMode = false
        hotkey.registerCancel()
        overlay.show(state: state)
        recognize(saved.take, settingsSnapshot: snapshot, retry: true, stopped: ProcessInfo.processInfo.systemUptime)
    }

    private func recognize(_ take: RawTake, settingsSnapshot: AppSettings, retry: Bool, stopped: TimeInterval) {
        stopTime = stopped
        targetPID = retry ? nil : NSWorkspace.shared.frontmostApplication?.processIdentifier
        clipboardRevision = NSPasteboard.general.changeCount
        retrying = retry
        deliverySettings = settingsSnapshot
        activeTake = RetryRecording(take: take, model: settingsSnapshot.model)
        state.recordingState = .transcribing
        state.statusText = reloadTask == nil ? "Transcribing…" : "Loading model…"
        state.audioLevel = 0   // freeze the meter; we're no longer capturing
        // ESC stays armed through transcription and Prompting: it discards the output.

        let id = takeID
        let transcription = self.transcription
        let promptRefiner = self.promptRefiner
        let promptMode = state.promptingMode   // captured for THIS take
        let reload = reloadTask
        // A task group has to await its cancelled children. Keep a separate UI
        // deadline so a tardy native call or model load cannot hold the pill open.
        let budget = settingsSnapshot.model.isCloud
            ? 2 * Constants.cloudTranscriptionTimeout : Constants.transcriptionTimeout
        deadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000)) }
            catch { return }
            guard let self, self.takeID == id, !Task.isCancelled else { return }
            self.transcribeTask?.cancel()
            self.transcription.engine.requestAbort()
            self.finish(.failure("Recognition timed out"), raw: nil, id: id)
            self.takeID &+= 1
        }
        // Resample + trim + whisper all run off the main actor; only finish() hops back.
        transcribeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }   // rebind: a weak `var` capture is a Swift 6 error in a @Sendable closure

            // A muted or disconnected input delivers exact zeros. Don't feed whisper a
            // silent clip (it hallucinates); quiet nonzero audio still goes through.
            if take.isEmpty || take.isDigitalSilence {
                await MainActor.run { if self.takeID == id { self.activeTake = nil } }
                await MainActor.run { self.finish(.failure("No audio detected. Is the mic muted?"), raw: nil, id: id) }
                return
            }
            let samples = AudioCaptureService.finalize(take, trim: !retry)

            // The model was evicted while idle: the reload started with the recording.
            if let reload {
                let ok = await reload.value
                await MainActor.run {
                    guard self.takeID == id else { return }
                    self.reloadTask = nil
                    self.unloadedForIdle = !ok
                    self.state.statusText = "Transcribing…"
                }
                guard ok else {
                    await MainActor.run { self.finish(.failure("Model failed to load"), raw: nil, id: id) }
                    return
                }
            }
            guard !Task.isCancelled else { return }

            let result = await transcription.transcribe(samples: samples, settings: settingsSnapshot)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.takeID == id else { return }
                self.deadline?.cancel()
                self.deadline = nil
            }
            guard !Task.isCancelled else { return }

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
                        finalResult = TranscriptionResult(text: refined, duration: result.duration,
                                                          originalRecognition: result.originalRecognition)
                        raw = result.text
                    } else {
                        Log.warning("Prompt refinement returned nothing, using raw transcription")
                        let reason = promptRefiner.lastError ?? "Prompting failed"
                        await MainActor.run {
                            guard self.takeID == id else { return }
                            self.notify("Prompting fell back to plain text", "\(reason) Your dictation was pasted as spoken.")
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
            let toFinish = finalResult   // immutable copies for the @Sendable hop
            let rawForHistory = raw
            if settingsSnapshot.autoPaste && !retry && finalResult.success {
                await self.waitForModifiers(id: id)
            }
            await MainActor.run { self.finish(toFinish, raw: rawForHistory, id: id) }
        }
    }

    private func waitForModifiers(id: Int) async {
        let end = ProcessInfo.processInfo.systemUptime + 0.6
        while id == takeID && !AutoPasteService.modifiersReleased && ProcessInfo.processInfo.systemUptime < end {
            do { try await Task.sleep(nanoseconds: 10_000_000) } catch { return }
        }
    }

    private func finish(_ result: TranscriptionResult, raw: String?, id: Int) {
        guard id == takeID else {
            Log.debug("Stale take #\(id) finished after cancel, output dropped")
            return
        }
        transcribeTask = nil
        deadline?.cancel()
        deadline = nil
        let recording = activeTake
        activeTake = nil
        let s = deliverySettings ?? settings.settings
        deliverySettings = nil
        defer { if loadAfterTake { loadModel() } }
        hotkey.unregisterCancel()
        if result.wasCancelled {
            settle(.cancelled, "Cancelled")
            return
        }
        guard result.success, !result.text.isEmpty else {
            if let recording { state.retryRecording = recording }
            fail(result.errorMessage ?? "No speech detected")
            return
        }
        if retrying { state.retryRecording = nil }
        if let recording, recording.unusuallyShort(raw ?? result.text) {
            state.retryRecording = recording
            notify("Check your transcription", "Very little text for this recording. You can retry it in Talkty.")
        }
        let text = result.text
        state.lastText = text
        Log.info("Take #\(id): \(text.count) chars, stop to result \(Int(1000 * (ProcessInfo.processInfo.systemUptime - stopTime)))ms")

        var clipboardOK = true
        let changedClipboard = clipboardRevision != NSPasteboard.general.changeCount
        let sameTarget = AutoPasteService.destinationUnchanged(
            expectedApp: targetPID, currentApp: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            expectedRevision: clipboardRevision, currentRevision: NSPasteboard.general.changeCount)
        let willInsert = s.autoPaste && !retrying && sameTarget
        // The standard paste path owns the write. Avoid clearing the board
        // twice and preserve the original items until the destination is known.
        let pasteWrites = willInsert && AutoPasteService.method == .paste
        if s.copyToClipboard && !changedClipboard && !pasteWrites {
            clipboardOK = clipboard.setText(text)
            Log.debug("Clipboard set (\(text.count) chars): \(clipboardOK)")
        }
        if changedClipboard && (s.copyToClipboard || s.autoPaste) {
            notify("Clipboard changed", "Your newer copy is untouched. The transcription is in History.")
        } else if s.autoPaste && !retrying && !sameTarget {
            if !s.copyToClipboard { clipboardOK = clipboard.setText(text) }
            notify("Paste skipped", "The active app changed. Your text is available in History.")
        }
        if willInsert {
            // Continuous dictation: separate this take from the previous one. Only the
            // pasted text gets the space; the clipboard keeps the clean transcription.
            let pasteText = continuesPreviousTake ? " " + text : text
            switch autoPaste.insert(pasteText, keepOnClipboard: s.copyToClipboard ? text : nil) {
            case .pasted:
                lastPasteAt = Date()
                clipboardOK = true   // the paste path wrote the pasteboard itself
                Log.info("Auto-paste: inserted \(pasteText.count) chars at cursor"
                    + (continuesPreviousTake ? " (continuation)" : ""))
            case .needsPermission:
                if !s.copyToClipboard || pasteWrites { clipboardOK = clipboard.setText(text) }
                Log.warning("Auto-paste: needs Accessibility, text on clipboard (⌘V to paste)")
                remindAccessibilityOnce()
            case .failed:
                if !s.copyToClipboard || pasteWrites { clipboardOK = clipboard.setText(text) }
                Log.error("Auto-paste: insert failed, text on clipboard")
                notify("Auto-paste failed", clipboardOK ? "Your text is on the clipboard. Press ⌘V to paste."
                                                       : "Your text is saved in History.")
            }
        }
        history.add(HistoryEntry(text: text, durationSeconds: result.duration, rawTranscription: raw,
                                 originalRecognition: result.originalRecognition))
        Log.debug("History: entry added")
        NotificationCenter.default.post(name: .talktyHistoryChanged, object: nil)

        if !clipboardOK {
            // The text is safe in History; say so instead of claiming "Copied".
            fail("Clipboard unavailable, saved to History")
            return
        }
        let delivered = changedClipboard || (!s.copyToClipboard && !willInsert) ? "In History"
            : s.copyToClipboard ? "Copied" : "Done"
        settle(.copied, delivered)
        if s.soundFeedback { Sounds.done() }
        if s.showNotification { notify("Transcribed", text) }
    }

    /// A take that produced nothing usable. The pill shows the reason a bit longer.
    private func fail(_ message: String) {
        Log.info("Take #\(takeID): no usable result")
        state.recordingState = .failed
        state.statusText = message
        if settings.settings.soundFeedback { Sounds.cancel() }
        resetSoon(after: Constants.failureResetDelay)
        armIdleTimer()
    }

    private func settle(_ newState: RecordingState, _ status: String) {
        state.recordingState = newState
        state.statusText = status
        resetSoon()
        armIdleTimer()
    }

    /// ESC. While recording: drop the audio. While transcribing or Prompting: abort the
    /// engine / request and discard whatever result still arrives.
    func cancel() {
        switch state.recordingState {
        case .listening:
            Log.info("✕ Dictation cancelled (ESC)")
            stopTimer()
            audio.cancel()
            if recordingSettings?.duckVolumeWhileRecording == true {
                ducking.restore()
            }
            recordingSettings = nil
        case .transcribing:
            Log.info("✕ Transcription cancelled (ESC), output discarded")
            takeID &+= 1
            deadline?.cancel()
            deadline = nil
            activeTake = nil
            deliverySettings = nil
            transcribeTask?.cancel()
            transcribeTask = nil
            transcription.engine.requestAbort()
        default:
            return
        }
        hotkey.unregisterCancel()
        if settings.settings.soundFeedback { Sounds.cancel() }
        settle(.cancelled, "Cancelled")
        if loadAfterTake { loadModel() }
    }

    // MARK: Timer + reset

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let startedAt = self.startedAt else { return }
                self.state.elapsed = Date().timeIntervalSince(startedAt)
            }
        }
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
            self.state.recordingState = self.state.modelLoaded ? .idle : .noModel
            self.state.statusText = self.state.modelLoaded ? "Ready" : "No model"
            self.state.audioLevel = 0
        }
        resetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func notify(_ title: String, _ body: String) {
        Notifications.show(title: title, body: body)
    }

    // MARK: Auto-paste permission

    /// If auto-paste is enabled without Accessibility, surface the system prompt
    /// (with its "Open System Settings" button). Called when settings are applied.
    func ensureAutoPastePermission() {
        guard settings.settings.autoPaste, !PermissionsService.hasAccessibility else { return }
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
    static let talktyHistoryChanged = Notification.Name("talktyHistoryChanged")
    static let talktyShowOnboarding = Notification.Name("talktyShowOnboarding")
}
