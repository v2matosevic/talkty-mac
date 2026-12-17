import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers
import TalktyKit

/// Backs the main window's history list, reloading on transcription changes.
@MainActor
final class MainViewModel: ObservableObject {
    @Published var history: [HistoryEntry] = []
    @Published var searchText = ""
    /// Id of the entry whose copy just succeeded, for a brief "Copied" flash.
    @Published var copiedId: UUID?
    private let store: HistoryStore
    private let clipboard: ClipboardService
    @Published var page: Page = .history
    @Published var starredOnly = false
    @Published var selected: UUID?
    @Published var detail: HistoryEntry?
    @Published var focusRequest = 0

    func key(_ key: UInt16, command: Bool) -> Bool {
        guard page == .history, detail == nil else { return false }
        if command && key == 3 { focusRequest &+= 1; return true }
        let items = filtered
        guard !items.isEmpty else { return false }
        let index = items.firstIndex { $0.id == selected }
        switch key {
        case 125, 126:
            guard !command else { return false }
            let step = key == 125 ? 1 : -1
            let current = index ?? (step > 0 ? -1 : items.count)
            selected = items[min(items.count - 1, max(0, current + step))].id
        case 36, 76:
            let entry = items[index ?? 0]
            if command { detail = entry } else { copy(entry) }
        default: return false
        }
        return true
    }
    private var cancellables = Set<AnyCancellable>()
    private var copiedReset: DispatchWorkItem?

    init(history store: HistoryStore, clipboard: ClipboardService = ClipboardService()) {
        self.clipboard = clipboard
        self.store = store
        store.$entries.sink { [weak self] entries in self?.history = entries }.store(in: &cancellables)
    }

    var filtered: [HistoryEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return history.filter {
            (!starredOnly || $0.isStarred) && (q.isEmpty || $0.text.localizedCaseInsensitiveContains(q)
                || $0.spoken.localizedCaseInsensitiveContains(q)
                || $0.rawTranscription?.localizedCaseInsensitiveContains(q) == true)
        }
    }

    func star(_ entry: HistoryEntry) { store.toggleStar(id: entry.id) }

    /// Copy the entry's text (the generated prompt for a Prompting take). Only a
    /// successful pasteboard write shows the "Copied" flash.
    func copy(_ entry: HistoryEntry) { copy(entry.text, id: entry.id) }
    private func copy(_ text: String, id: UUID) {
        guard clipboard.setText(text) else {
            Log.warning("History: clipboard write failed")
            return
        }
        copiedId = id
        copiedReset?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.copiedId = nil }
        copiedReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func delete(_ entry: HistoryEntry) {
        store.remove(id: entry.id)
    }
    func clearHistory() { store.clearUnstarred(); searchText = ""; starredOnly = false }

    /// Export the full history to a user-chosen .txt file, newest first.
    func export() {
        guard !history.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "talkty-history.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let body = history.map { entry in
            var line = "[\(f.string(from: entry.timestamp))]  \(entry.text)"
            if let raw = entry.rawTranscription { line += "\n    (you said) \(raw)" }
            return line
        }.joined(separator: "\n")
        try? body.write(to: url, atomically: true, encoding: .utf8)
    }
}

enum Page: String, CaseIterable {
    case history = "History", models = "Models", words = "Words", settings = "Settings"
    var icon: String {
        switch self {
        case .history: "clock"
        case .models: "square.3.layers.3d"
        case .words: "book"
        case .settings: "slider.horizontal.3"
        }
    }
}

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let vm: MainViewModel
    private let preferences: SettingsViewModel
    private let models = ModelManager()
    private var keyMonitor: Any?

    init(state: AppState, history: HistoryStore, settings: SettingsStore,
         onToggle: @escaping () -> Void, onApply: @escaping () -> Void) {
        vm = MainViewModel(history: history)
        preferences = SettingsViewModel(store: settings, state: state, onApply: onApply)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 492, height: 600),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.delegate = self
        window.title = "Talkty"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(Theme.bg)
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 432, height: 490)
        window.center()
        window.contentView = NSHostingView(rootView:
            MainView(state: state, vm: vm, history: history, preferences: preferences, models: models, onToggle: onToggle))
    }

    func show(_ page: Page) {
        if !window.isVisible { preferences.reload() }
        vm.page = page
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window == self.window, self.window.attachedSheet == nil,
                      event.modifierFlags.intersection([.option, .control, .shift]).isEmpty,
                      self.vm.key(event.keyCode, command: event.modifierFlags.contains(.command)) else { return event }
                return nil
            }
        }
        if page == .settings { preferences.startPermissionWatch() }
        models.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        preferences.cancel()
        preferences.stopPermissionWatch()
    }
}

struct TalktyMark: View {
    var body: some View {
        HStack(spacing: 2) {
            ForEach([12, 21, 16], id: \.self) { height in
                Capsule().fill(Theme.red).frame(width: 4, height: CGFloat(height))
            }
        }
    }
}

struct MainView: View {
    @ObservedObject var state: AppState
    @ObservedObject var vm: MainViewModel
    @ObservedObject var history: HistoryStore
    @ObservedObject var preferences: SettingsViewModel
    @ObservedObject var models: ModelManager
    let onToggle: () -> Void
    @State private var choosingDestination = false
    @State private var about = false
    @State private var confirmClear = false
    @State private var showRetry = false
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            HStack(spacing: 2) {
                ForEach(Page.allCases, id: \.self) { page in
                    Button { vm.page = page } label: {
                        HStack(spacing: 7) {
                            Image(systemName: page.icon)
                            Text(page.rawValue)
                        }
                        .font(.system(size: 12, weight: vm.page == page ? .semibold : .regular))
                        .foregroundStyle(vm.page == page ? Theme.textPrimary : Theme.textMuted)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(vm.page == page ? Color(hex: 0x383940) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.padding(3).background(Theme.card, in: RoundedRectangle(cornerRadius: 11)).padding(.horizontal, 22)
            if let update = state.updateAvailable, let link = URL(string: update.downloadURL) {
                Link("Download Talkty \(update.latestVersion)", destination: link)
                    .foregroundStyle(Theme.green).font(.caption).padding(.top, 8)
            }
            switch vm.page {
            case .history: historyPage
            case .models: ModelsPage(state: state, vm: preferences, models: models)
            case .words: WordsPage(vm: preferences, history: history)
            case .settings:
                SettingsView(vm: preferences, state: state, history: history, onSave: { vm.page = .history },
                             onCancel: { preferences.reload(); vm.page = .history })
            }
        }
        .background(Theme.bg).foregroundStyle(Theme.textPrimary)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $about) {
            AboutView(version: UpdateService().currentVersion)
                .overlay(alignment: .topTrailing) {
                    Button("Done") { about = false }.padding().keyboardShortcut(.cancelAction)
                }
        }
        .sheet(isPresented: $choosingDestination) { DraftPicker(state: state) }
        .sheet(item: $vm.detail) { entry in
            EntryDetail(entry: entry, vm: preferences, onCopy: { vm.copy(entry) })
        }
        .alert("Clear unstarred history?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) { vm.clearHistory() }
        }
        .onChange(of: vm.page) { _, page in
            if page != .settings { preferences.cancel() }
            if page == .models { models.refresh() }
        }
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            TalktyMark()
            Text("Talkty").font(.system(size: 16, weight: .bold))
            Spacer()
            if state.recordingState == .listening && vm.page != .history {
                SignalBars(meter: state.meter)
                Text(state.elapsedDisplay).font(Theme.mono(12))
            } else if state.recordingState == .transcribing {
                ProcessingBars()
            } else {
                HStack(spacing: 7) {
                    Circle().fill(state.modelLoaded && !state.sleeping ? Theme.green : Theme.orange)
                        .frame(width: 6, height: 6)
                    Text(badge).font(.system(size: 11, weight: .semibold))
                }.padding(.horizontal, 12).padding(.vertical, 6).background(Theme.card, in: Capsule())
                .help(state.statusText)
            }
            Button { about = true } label: {
                Image(systemName: "info.circle").foregroundStyle(Theme.textMuted)
            }.buttonStyle(.plain).help("About Talkty")
        }
        .padding(.leading, 84).padding(.trailing, 24).frame(height: 52)
    }

    private var badge: String {
        if state.preparing { return "Loading" }
        if state.sleeping { return "Idle" }
        if !state.modelLoaded { return "Choose model" }
        if state.applied.model.isCloud { return "Cloud" }
        return state.applied.useGPU ? "Metal" : "CPU"
    }

    private var controls: some View {
        HStack(spacing: 13) {
            let recording = state.recordingState == .listening
            Button {
                if state.recordingState == .noModel { vm.page = .models } else { onToggle() }
            } label: {
                Image(systemName: recording ? "stop.fill" : "mic")
                    .font(.system(size: 18, weight: .semibold)).foregroundStyle(Theme.bg)
                    .frame(width: 38, height: 38).background(Theme.red, in: Circle())
                    .padding(4).background(Theme.red.opacity(0.14), in: Circle())
            }.buttonStyle(.plain).disabled(state.recordingState == .transcribing)
                .accessibilityLabel(recording ? "Stop recording" : "Start recording")
            Text(recording ? state.elapsedDisplay : state.hotkeyDisplay)
                .font(Theme.mono(12, .semibold)).padding(.horizontal, 10).frame(height: 23)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 6))
                .help(state.applied.pushToTalk ? "Hold to record" : "Press to start or stop")
            Group {
                if recording { SignalBars(meter: state.meter) }
                else if state.recordingState == .transcribing { ProcessingBars() }
                else {
                    HStack(spacing: 3) {
                        ForEach(0..<14, id: \.self) { _ in
                            Circle().fill(Theme.textFaint.opacity(0.45)).frame(width: 2, height: 2)
                        }
                    }
                }
            }.frame(maxWidth: .infinity)
            Menu {
                ForEach(ModelCatalog.all.filter { $0.isCloud ? preferences.hasStoredKey : models.isDownloaded($0.id) }) { model in
                    Button(model.displayName) { preferences.choose(model) }
                }
                Divider()
                Button("Manage models…") { vm.page = .models }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: state.applied.model.isCloud ? "cloud" : "desktopcomputer")
                    Text(state.applied.model.displayName).lineLimit(1)
                }.foregroundStyle(Theme.textPrimary)
            }.menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 162).disabled(state.busy)
            Button { choosingDestination = true } label: {
                Image(systemName: state.destination == nil ? "cursorarrow" : "square.and.pencil")
                    .font(.system(size: 16)).foregroundStyle(state.destination == nil ? Theme.textMuted : Theme.green)
            }.buttonStyle(.plain).disabled(state.busy).help(state.destination?.label ?? state.applied.outputName)
        }
        .font(.system(size: 12)).padding(.vertical, 17)
    }

    private var historyPage: some View {
        VStack(spacing: 0) {
            controls
            if let draft = state.destination {
                Text("Draft · " + draft.label).lineLimit(1).font(.caption).foregroundStyle(Theme.green).padding(.bottom, 8)
            }
            if history.persistenceError || state.recoveryWarning != nil {
                Text(history.persistenceError ? "History unavailable. New results are in memory only." : state.recoveryWarning ?? "")
                    .foregroundStyle(Theme.orange).font(.caption).padding(.bottom, 8)
            }
            if !state.retries.isEmpty {
                DisclosureGroup("To retry (\(state.retries.count))", isExpanded: $showRetry) {
                    ForEach(state.retries) { item in RetryRow(item: item, state: state) }
                }.font(.system(size: 12)).foregroundStyle(Theme.orange).padding(.bottom, 12)
            }
            searchField
            let results = vm.filtered
            if results.isEmpty {
                Text(vm.history.isEmpty ? "Your transcriptions will appear here." : "No matching results.")
                    .foregroundStyle(Theme.textMuted).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(results) { entry in
                                HistoryRow(entry: entry, selected: vm.selected == entry.id, copied: vm.copiedId == entry.id,
                                           onCopy: { vm.copy(entry) }, onStar: { vm.star(entry) },
                                           onDetails: { vm.detail = entry }, onDelete: { vm.delete(entry) })
                                    .id(entry.id)
                            }
                        }
                    }
                    .onChange(of: vm.selected) { _, id in if let id { reader.scrollTo(id) } }
                }
            }
            HStack {
                Text("\(results.count) result\(results.count == 1 ? "" : "s")")
                Spacer()
                Text("↵ Copy     ⌘↵ Details").font(.system(size: 11))
                Menu {
                    Button("Export history…") { vm.export() }
                    Button("Clear unstarred…", role: .destructive) { confirmClear = true }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 26)
                    .disabled(vm.history.isEmpty)
            }.font(.system(size: 11)).foregroundStyle(Theme.textMuted).frame(height: 40)
        }
        .padding(.horizontal, 22)
        .onChange(of: vm.focusRequest) { _, _ in searching = true }
        .onChange(of: vm.searchText) { _, _ in vm.selected = vm.filtered.first?.id }
        .onChange(of: vm.starredOnly) { _, _ in vm.selected = vm.filtered.first?.id }
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
            TextField("Search history", text: $vm.searchText).textFieldStyle(.plain).focused($searching)
                .foregroundStyle(Theme.textPrimary)
            if !vm.searchText.isEmpty {
                Button { vm.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
            } else { Text("⌘ F").font(Theme.mono(11)) }
            Divider().frame(height: 18)
            Button { vm.starredOnly.toggle() } label: {
                HStack {
                    Image(systemName: vm.starredOnly ? "star.fill" : "star")
                    Text("\(vm.history.filter(\.isStarred).count)")
                }.foregroundStyle(vm.starredOnly ? Theme.orange : Theme.textMuted)
            }.buttonStyle(.plain).help("Show starred results")
        }
        .foregroundStyle(Theme.textMuted).font(.system(size: 13))
        .padding(.horizontal, 13).frame(height: 38)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 10)).padding(.bottom, 8)
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry
    let selected: Bool
    let copied: Bool
    let onCopy: () -> Void
    let onStar: () -> Void
    let onDetails: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onDetails) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.text).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                    HStack {
                        Text(entry.timestamp, format: .dateTime.hour().minute())
                        if entry.isPrompt { Text("Prompt") }
                        if entry.recovered == true { Text("Recovered") }
                        if hovering || selected, let delay = entry.stopToText { Text("\(Int(delay * 1000)) ms") }
                    }.font(.system(size: 10)).foregroundStyle(Theme.textMuted)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            Button(action: onStar) {
                Image(systemName: entry.isStarred ? "star.fill" : "star")
                    .foregroundStyle(entry.isStarred ? Theme.orange : Theme.textMuted)
                    .opacity(entry.isStarred || hovering || selected ? 1 : 0)
            }.help(entry.isStarred ? "Unstar" : "Keep beyond 50 results")
            Button(action: onCopy) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied ? Theme.green : Theme.textMuted)
            }.help("Copy result")
        }
        .buttonStyle(.plain).padding(.horizontal, 7).frame(height: 49)
        .background(selected || hovering ? Theme.card : .clear, in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.border).frame(height: 1) }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Copy", action: onCopy)
            Button("Details and spelling…", action: onDetails)
            Button(entry.isStarred ? "Unstar" : "Star", action: onStar)
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}
