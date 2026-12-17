import AppKit
import SwiftUI
import CryptoKit
import TalktyKit

/// Off-screen rendering of key views to PNGs (via ImageRenderer) so the UI can be
/// inspected without a display or Screen Recording permission. Invoked with
/// `Talkty --render [outdir]`. Note: AppKit-backed controls (Picker/TextEditor)
/// may render blank — this verifies the custom-drawn layout/colors, not those.
@MainActor
enum PreviewRenderer {
    static func run(outDir: String) {
        let dir = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let isolated = dir.appendingPathComponent(UUID().uuidString)
        let store = SettingsStore(url: isolated.appendingPathComponent("settings.json"))
        let vm = SettingsViewModel(store: store, onApply: {})
        vm.draft.autoPaste = true   // show the auto-paste row + its Accessibility indicator
        let models = ModelManager()
        // Render the sections directly (ImageRenderer doesn't lay out ScrollView content).
        render(ZStack(alignment: .top) {
                   Theme.bg
                   SettingsSections(vm: vm, section: .recording).padding(20)
               },
               size: CGSize(width: 440, height: 690), name: "settings", dir: dir)

        render(overlay(.listening, level: 0.6, elapsed: 12),
               size: CGSize(width: 240, height: 64), name: "overlay-listening", dir: dir)
        render(overlay(.transcribing, level: 0, elapsed: 0),
               size: CGSize(width: 240, height: 64), name: "overlay-transcribing", dir: dir)
        render(overlay(.copied, level: 0, elapsed: 0),
               size: CGSize(width: 240, height: 64), name: "overlay-copied", dir: dir)
        render(overlay(.failed, level: 0, elapsed: 0),
               size: CGSize(width: 240, height: 64), name: "overlay-accessibility", dir: dir)

        let mainState = AppState()
        mainState.recordingState = .idle
        mainState.modelLoaded = true
        mainState.preparationTime = 0.314
        mainState.applied = AppSettings()
        vm.draft = AppSettings()
        vm.draft.fillDefaultsIfNeeded()
        vm.draft.customVocabulary?.insert(contentsOf: ["Talkty", "Hephaestus", "Codex"], at: 0)
        vm.refreshWords()
        let history = HistoryStore(url: isolated.appendingPathComponent("history.json"), key: { _ in
            throw CocoaError(.fileNoSuchFile)
        })
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = ClipboardService(pasteboard: board)
        let mainVM = MainViewModel(history: history, clipboard: clipboard)
        mainVM.history = [
            "Keep the phone number optional. Do not publish the website until Friday.",
            "Change the timeout from 15 seconds to 50 seconds.",
            "Use TypeScript and PostgreSQL.",
            "Test the mobile layout.",
            "Keep the staging site private.",
            "Reply to the design feedback.",
            "Enable dark mode in the editor.",
            "Open the project in Visual Studio Code."
        ].enumerated().map { index, text in
            var entry = HistoryEntry(text: text, timestamp: Date(timeIntervalSinceNow: Double(index) * -450), durationSeconds: 0.9)
            entry.starred = index == 0
            return entry
        }
        // Drive only the isolated view model. Never post events to a live window.
        precondition(mainVM.key(3, command: true) && mainVM.focusRequest == 1)
        precondition(mainVM.key(125, command: false) && mainVM.selected == mainVM.history[0].id)
        precondition(mainVM.key(125, command: false) && mainVM.selected == mainVM.history[1].id)
        precondition(mainVM.key(36, command: false) && clipboard.getText() == mainVM.history[1].text)
        precondition(mainVM.key(36, command: true) && mainVM.detail == mainVM.history[1])
        mainVM.detail = nil
        mainVM.starredOnly = true
        precondition(mainVM.filtered.count == 1)
        mainVM.starredOnly = false
        mainVM.selected = nil
        mainVM.copiedId = nil
        mainVM.searchText = "PostgreSQL"
        precondition(mainVM.filtered.count == 1)
        mainVM.searchText = ""
        let dashboard = MainView(state: mainState, vm: mainVM, history: history,
                                 preferences: vm, models: models, onToggle: {})
        for page in Page.allCases {
            mainVM.page = page
            renderHosted(dashboard, size: CGSize(width: 492, height: 600),
                         name: page == .history ? "main" : page.rawValue.lowercased() + "-page", dir: dir)
        }
        mainVM.page = .history
        var sample = mainVM.history[2]
        sample.original = "Use type script and post gres."
        sample.stopToText = 0.22
        sample.modelName = "Turbo Q5"
        renderHosted(EntryDetail(entry: sample, vm: vm, onCopy: {}), size: CGSize(width: 424, height: 425),
                     name: "details", dir: dir)
        mainState.recordingState = .listening
        fill(mainState, level: 0.65)
        mainState.elapsed = 36
        renderHosted(dashboard, size: CGSize(width: 432, height: 490), name: "main-small", dir: dir)
        mainState.recordingState = .idle
        mainVM.searchText = "No matching content"
        renderHosted(dashboard, size: CGSize(width: 492, height: 600), name: "main-search", dir: dir)
        render(OnboardingView(hotkey: "⌥Q", onOpenSettings: {}, onGetStarted: {}),
               size: CGSize(width: 500, height: 420), name: "onboarding", dir: dir)
        render(AboutView(version: "1.0.0"),
               size: CGSize(width: 400, height: 340), name: "about", dir: dir)

        render(IconView(), size: CGSize(width: 1024, height: 1024), name: "icon_1024", dir: dir)

        print("rendered previews to \(outDir)")
    }

    private static func fill(_ state: AppState, level: Float) {
        for sample: Float in [0.02, 0.08, 0.21, 0.55, 0.12, 0.01, 0.35, 0.85, 0.08, 0.15, 0.04] {
            state.meter.add(sample * level)
        }
    }

    private static func overlay(_ rs: RecordingState, level: Float, elapsed: TimeInterval) -> some View {
        let s = AppState()
        s.recordingState = rs; fill(s, level: level); s.elapsed = elapsed
        if rs == .copied { s.statusText = "Copied" }
        if rs == .failed { s.statusText = "Allow Accessibility\nCopied. Press ⌘V" }
        return ZStack { Color(hex: 0x2A2A30); OverlayView(state: s) }
    }

    struct IconView: View {
        var body: some View {
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .fill(LinearGradient(colors: [Color(hex: 0x292A30), Theme.bg], startPoint: .top, endPoint: .bottom))
                .frame(width: 824, height: 824)
                .overlay(TalktyMark().scaleEffect(25))
                .shadow(color: .black.opacity(0.28), radius: 34, y: 22)
                .frame(width: 1024, height: 1024)
        }
    }

    // ImageRenderer cannot render an AppKit search field or the lazy rows
    // of a ScrollView. Host the view offscreen without ordering a window in.
    private static func renderHosted(_ view: some View, size: CGSize, name: String, dir: URL) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
    }

    private static func render(_ view: some View, size: CGSize, name: String, dir: URL) {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 2
        guard let img = renderer.nsImage,
              let tiff = img.tiffRepresentation,
              let bmp = NSBitmapImageRep(data: tiff),
              let png = bmp.representation(using: .png, properties: [:]) else {
            print("failed to render \(name)"); return
        }
        try? png.write(to: dir.appendingPathComponent("\(name).png"))
    }
}
