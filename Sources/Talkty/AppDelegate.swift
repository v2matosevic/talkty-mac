import AppKit
import TalktyKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = SettingsStore()
    private let history = HistoryStore()
    private let state = AppState()
    private let overlay = OverlayController()
    private let update = UpdateService()

    private var dictation: DictationController!
    private var statusItem: StatusItemController!

    private var mainWindow: MainWindowController?
    private var aboutWindow: AboutWindowController?
    private var onboardingWindow: OnboardingWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSSetUncaughtExceptionHandler { exception in
            Log.error("Uncaught exception: \(exception.name.rawValue) — \(exception.reason ?? "")")
        }
        Log.info("Talkty launching (build \(update.currentVersion))")
        Log.info("Logs: \(AppPaths.logsDir.path)/latest.log")
        settings.update {   // one coalesced write: each update() is a full encode + atomic file rewrite
            $0.launchAtLogin = LoginItemService.isEnabled   // reflect real login-item status
            $0.hints.appLaunchCount += 1
        }
        logStartupConfig()
        Log.info("History loaded: \(history.entries.count) entries")

        dictation = DictationController(state: state, settings: settings, history: history, overlay: overlay)
        statusItem = StatusItemController(state: state)
        wireStatusItem()
        observeNotifications()

        if settings.settings.showNotification { Notifications.requestAuthorization() }

        dictation.registerHotkey()
        // A replacement build can lose Accessibility while keeping auto-paste enabled.
        dictation.ensureAutoPastePermission()
        dictation.loadModel()

        // First run → onboarding; otherwise check for updates in the background.
        if !settings.settings.hints.hasCompletedOnboarding {
            showOnboarding()
        }
        Task { [weak self] in
            guard let self else { return }
            if let info = await self.update.checkForUpdates() {
                self.state.updateAvailable = info
                Log.info("Update available: \(info.latestVersion)")
            }
        }
    }

    private func wireStatusItem() {
        statusItem.onOpen = { [weak self] in self?.showMainWindow() }
        statusItem.onToggle = { [weak self] in self?.dictation.toggle() }
        statusItem.onOpenSettings = { [weak self] in self?.showSettings() }
        statusItem.onOpenAbout = { [weak self] in self?.showAbout() }
        statusItem.onQuit = { [weak self] in self?.quit() }
    }

    /// Log the effective config at launch so a tail of the log explains behavior.
    private func logStartupConfig() {
        let s = settings.settings
        let lang = s.autoDetectLanguage ? "auto" : s.language
        Log.info("Config — model=\(s.model.id) gpu=\(s.useGPU) hotkey=\(s.hotkey.displayString) lang=\(lang) "
            + "copyClipboard=\(s.copyToClipboard) autoPaste=\(s.autoPaste) duck=\(s.duckVolumeWhileRecording) "
            + "notify=\(s.showNotification) vocab=\(s.useCustomVocabulary) launchAtLogin=\(s.launchAtLogin)")
        Log.info("Permissions — mic=\(PermissionsService.microphoneStatus.rawValue == 3 ? "granted" : "not-granted") "
            + "accessibility=\(PermissionsService.hasAccessibility ? "granted" : "not-granted")")
    }

    func showMainWindow(_ page: Page = .history) {
        if mainWindow == nil {
            mainWindow = MainWindowController(state: state, history: history, settings: settings,
                onToggle: { [weak self] in self?.dictation.toggle() },
                onApply: { [weak self] in
                    guard let self else { return }
                    self.dictation.applySettings()
                    LoginItemService.setEnabled(self.settings.settings.launchAtLogin)
                    self.dictation.ensureAutoPastePermission()
                })
        }
        mainWindow?.show(page)
    }

    private func observeNotifications() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: .talktyOpenSettings, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showSettings() }
        }
        nc.addObserver(forName: .talktyShowOnboarding, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showOnboarding() }
        }
    }

    // MARK: Windows

    func showSettings() {
        showMainWindow(state.recordingState == .noModel ? .models : .settings)
    }

    func showAbout() {
        if aboutWindow == nil { aboutWindow = AboutWindowController(version: update.currentVersion) }
        aboutWindow?.show()
    }

    func showOnboarding() {
        if onboardingWindow == nil {
            onboardingWindow = OnboardingWindowController(
                hotkey: settings.settings.hotkey.displayString,
                onOpenSettings: { [weak self] in
                    self?.settings.update { $0.hints.hasCompletedOnboarding = true }
                    self?.showMainWindow(.models)
                },
                onFinish: { [weak self] in
                    self?.settings.update { $0.hints.hasCompletedOnboarding = true }
                })
        }
        onboardingWindow?.show()
    }

    // MARK: Lifecycle

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Re-opening the app (Finder/Spotlight/`open`, or a Dock click) surfaces the
    /// main window — otherwise a menu-bar app with no Dock icon appears to "do
    /// nothing" when launched a second time.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Log.debug("Reopen requested (hasVisibleWindows=\(flag)) → showing main window")
        showMainWindow()
        return true
    }

    private func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let write = dictation?.pendingRecoveryWrite else { return .terminateNow }
        Task {
            await write.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Runs on EVERY termination path (menu, ⌘Q, Apple Event, logout). Flush our
    /// own state, then _exit(0) to bypass ggml-metal's asserting C++ static
    /// destructors (see CLAUDE.md) — the OS reclaims everything.
    func applicationWillTerminate(_ notification: Notification) {
        Log.info("Talkty quitting")
        dictation.shutdown()
        settings.save()
        history.flush()   // history writes are async — drain before _exit
        Log.shared.flush()
        _exit(0)
    }
}
