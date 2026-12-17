import SwiftUI
import TalktyKit

enum PreferencePage: String, CaseIterable {
    case recording = "Recording", delivery = "Delivery", speed = "Speed", cloud = "Cloud"
    case destination = "Draft destination", permissions = "Mac permissions", general = "General", updates = "Setup and updates"
}

struct SettingsView: View {
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var state: AppState
    @ObservedObject var history: HistoryStore
    let onSave: () -> Void
    let onCancel: () -> Void
    @State private var section: PreferencePage?
    @State private var destination = false
    @State private var clear = false

    private func hint(_ page: PreferencePage) -> String {
        switch page {
        case .recording: vm.draft.hotkey.displayString
        case .delivery: vm.draft.outputName
        case .speed: vm.draft.useGPU ? "Metal" : "CPU"
        case .cloud: vm.hasStoredKey ? "Key saved" : "Add key"
        case .destination: state.destination?.label ?? "Hephaestus"
        case .permissions: "Check access"
        case .general: "Startup and history"
        case .updates: UpdateService().currentVersion
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let section {
                HStack {
                    Button { vm.cancel(); self.section = nil } label: { Label("Settings", systemImage: "chevron.left") }
                        .buttonStyle(.plain).foregroundStyle(Theme.textMuted)
                    Spacer()
                    Text(section.rawValue).font(.headline)
                }.padding(.horizontal, 22).padding(.top, 18)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        SettingsSections(vm: vm, section: section)
                        if section == .general {
                            Text("50 recent results plus starred items").foregroundStyle(Theme.textMuted)
                            Button("Clear unstarred history…") { clear = true }
                        }
                        if section == .permissions {
                            HStack {
                                Text(PermissionsService.hasMicrophone ? "Microphone granted" : "Microphone access needed")
                                Spacer()
                                Button("Microphone settings") { PermissionsService.openMicrophoneSettings() }
                            }
                            Text(history.persistenceError ? "History unavailable" : "History storage available")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }
                if section != .permissions && section != .updates { footer }
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(PreferencePage.allCases, id: \.self) { page in
                            Button {
                                if page == .destination { destination = true }
                                else { section = page }
                            } label: {
                                HStack(spacing: 12) {
                                    Text(page.rawValue).font(.system(size: 14, weight: .medium))
                                    Spacer()
                                    Text(hint(page)).foregroundStyle(Theme.textMuted).lineLimit(1).truncationMode(.middle)
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.textFaint)
                                }.contentShape(Rectangle()).frame(height: 48)
                            }.buttonStyle(.plain)
                            Divider()
                        }
                    }.padding(.horizontal, 23).padding(.top, 8)
                }
                HStack {
                    Button("Quit Talkty") { NSApp.terminate(nil) }.buttonStyle(.plain)
                    Spacer()
                    if vm.hasChanges {
                        SecondaryButton(title: "Cancel") { vm.reload() }
                        PrimaryButton(title: "Save") { vm.save() }.disabled(shortcutConflict)
                    }
                }.padding(.horizontal, 22).frame(height: 54)
            }
        }
        .background(Theme.bg)
        .onAppear { vm.startPermissionWatch() }
        .onDisappear { vm.cancel(); vm.stopPermissionWatch() }
        .sheet(isPresented: $destination) { DraftPicker(state: state) }
        .alert("Clear unstarred history?", isPresented: $clear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) { history.clearUnstarred() }
        }
    }

    private var shortcutConflict: Bool {
        (vm.draft.voiceCommands && vm.draft.hotkey == HotkeyConfig(keyCode: 13, modifiers: .option))
            || (vm.draft.pasteLastShortcut && vm.draft.hotkey == HotkeyConfig(keyCode: 12, modifiers: [.option, .shift]))
    }

    private var footer: some View {
        HStack {
            let conflict = shortcutConflict
            if conflict {
                Text("Choose a different dictation shortcut.")
                    .font(.system(size: 11)).foregroundStyle(Theme.orange)
            }
            Spacer()
            SecondaryButton(title: "Cancel") { vm.cancel(); onCancel() }
            PrimaryButton(title: "Save") { vm.save(); onSave() }.disabled(conflict)
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Theme.card.opacity(0.5))
        .overlay(Rectangle().frame(height: 1).foregroundStyle(Theme.border), alignment: .top)
    }
}

struct SettingsSections: View {
    @ObservedObject var vm: SettingsViewModel
    let section: PreferencePage

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch section {
            case .recording:
                shortcutSection
                microphoneSection
                playback
            case .delivery: delivery
            case .speed: speed
            case .cloud:
                cloudSection
                CheckRow(label: "Send vocabulary hints to supported cloud models", isOn: $vm.draft.sendCloudHints,
                         subtitle: "Only the hints you configure. Learned spellings stay on this Mac.")
                CheckRow(label: "Start cloud transcription during pauses", isOn: $vm.draft.earlyCloudTranscription,
                         subtitle: "May upload before you stop, even if you cancel. Can cost one extra request per take.")
                promptingSection
            case .permissions: accessibilityStatus
            case .general:
                CheckRow(label: "Launch at login", isOn: $vm.draft.launchAtLogin)
                CheckRow(label: "Sound feedback", isOn: $vm.draft.soundFeedback)
                CheckRow(label: "Show notification", isOn: $vm.draft.showNotification)
            case .updates: UpdateSection()
            case .destination: EmptyView()
            }
        }
    }

    // MARK: Prompting

    /// The ✦ "Prompting" feature: pick which OpenRouter model rewrites a dictation into a
    /// structured coding-agent prompt. The picked one leads; the rest fall back automatically.
    private var promptingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Prompting")
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Hover the recording pill and tap ✦ to turn a take into a clean, structured prompt for a coding AI agent (Claude Code, Codex, Cursor) instead of plain text.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider().background(Theme.border)
                    Text("Model that writes the prompt").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                    VStack(spacing: 0) {
                        let models = PromptingModels.all
                        ForEach(Array(models.enumerated()), id: \.element.id) { idx, m in
                            PromptingModelRow(model: m, selectedId: $vm.draft.promptingModelId)
                            if idx < models.count - 1 {
                                Divider().background(Theme.border).padding(.vertical, 8)
                            }
                        }
                    }
                    Text("Uses your OpenRouter key (above). If a model is unavailable, Talkty falls back to the others automatically.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Cloud (OpenRouter)

    /// Opt-in online transcription + the key that also powers Prompting. Local Whisper
    /// stays the private, offline default; nothing here sends audio unless a cloud model
    /// is selected.
    private var cloudSection: some View {
        return VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Cloud (OpenRouter)")
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("OpenRouter API key").font(.system(size: 12)).foregroundStyle(Theme.textMuted)
                        if vm.hasStoredKey {
                            Pill(text: "Saved", color: Theme.green)
                        }
                        Spacer()
                        if vm.hasStoredKey {
                            Button("Remove") { vm.removeOpenRouterKey() }
                                .buttonStyle(.plain)
                                .font(.system(size: 11)).foregroundStyle(Theme.red)
                        }
                    }
                    .padding(.bottom, 6)
                    SecureField(vm.hasStoredKey ? "Enter a new key to replace the saved one" : "sk-or-…",
                                text: $vm.openRouterKey)
                        .textFieldStyle(.plain)
                        .font(Theme.mono(12))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bg))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border, lineWidth: 1))
                    Text("Stored in your macOS Keychain. Get a key at openrouter.ai/keys. Cloud models send audio to OpenRouter and cost per use; local models stay fully offline. The same key powers Prompting (the ✦ toggle on the recording pill).")
                        .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                }
            }
        }
    }

    // MARK: Microphone

    private var microphoneSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Microphone")
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("", selection: micBinding) {
                        Text("System Default").tag(String?.none)
                        ForEach(vm.inputDevices) { d in Text(d.name).tag(String?.some(d.uid)) }
                    }
                    .labelsHidden().pickerStyle(.menu).tint(Theme.textPrimary)
                    .onChange(of: vm.draft.selectedMicrophoneId) { vm.refreshMicVolume() }

                    if vm.micVolume != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Input volume").font(.system(size: 12)).foregroundStyle(Theme.textMuted)
                                Spacer()
                                Text("\(Int((vm.micVolume ?? 0) * 100))%")
                                    .font(Theme.mono(12)).foregroundStyle(Theme.textPrimary)
                            }
                            NativeSlider(value: micVolumeBinding)
                            Text("Changes the input level in System Settings.")
                                .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                        }
                    }

                    HStack(spacing: 10) {
                        Button { vm.toggleTest() } label: {
                            Text(vm.testing ? "Stop" : "Test").font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Theme.textPrimary)
                                .padding(.horizontal, 16).padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border, lineWidth: 1))
                        }.buttonStyle(.plain)
                        LevelBar(fraction: Double(vm.testLevel), color: Theme.green, height: 8)
                    }
                    if !vm.testStatus.isEmpty {
                        Text(vm.testStatus).font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                    }
                }
            }
        }
    }
    private var micBinding: Binding<String?> {
        Binding(get: { vm.draft.selectedMicrophoneId }, set: { vm.draft.selectedMicrophoneId = $0 })
    }
    private var micVolumeBinding: Binding<Double> {
        Binding(get: { Double(vm.micVolume ?? 0) }, set: { vm.setMicVolume(Float($0)) })
    }

    private var playback: some View {
        VStack(alignment: .leading, spacing: 10) {
            CheckRow(label: "Lower playback", isOn: $vm.draft.duckVolumeWhileRecording,
                     subtitle: "Restore the previous volume unless you change it.")
            if vm.draft.duckVolumeWhileRecording {
                Stepper(value: $vm.draft.volumeDuckLevel, in: 0.05...1.0, step: 0.05) {
                    Text("Keep \(Int((vm.draft.volumeDuckLevel * 100).rounded()))% of current volume")
                }.padding(.leading, 28)
            }
        }
    }

    private var delivery: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(vm.draft.outputName).font(.headline)
            CheckRow(label: "Copy to clipboard", isOn: $vm.draft.copyToClipboard)
            CheckRow(label: "Auto-paste at cursor", isOn: $vm.draft.autoPaste,
                     subtitle: "If the destination changes, find your result in History.")
            CheckRow(label: "Paste last result (⌥⇧Q)", isOn: $vm.draft.pasteLastShortcut)
            if vm.draft.autoPaste || vm.draft.pasteLastShortcut { accessibilityStatus }
        }
    }

    private var speed: some View {
        VStack(alignment: .leading, spacing: 18) {
            CheckRow(label: "Metal GPU acceleration", isOn: $vm.draft.useGPU, subtitle: "Recommended on Apple Silicon")
            CheckRow(label: "Faster finish", isOn: $vm.draft.fasterFinish,
                     subtitle: "Transcribe locally during pauses. Only reuse identical recordings.")
            CheckRow(label: "Free memory when idle", isOn: $vm.draft.unloadModelWhenIdle,
                     subtitle: "Unload after 15 minutes. Reload while you speak.")
            CheckRow(label: "Careful mode", isOn: $vm.draft.enhancedDecoding,
                     subtitle: "Compare five alternatives locally. Slower.")
        }
    }

    /// Inline Accessibility status shown under the auto-paste row.
    private var accessibilityStatus: some View {
        HStack(spacing: 6) {
            Image(systemName: vm.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(vm.accessibilityGranted ? Theme.green : Theme.orange)
            Text(vm.accessibilityGranted ? "Accessibility granted" : "Accessibility needed to paste")
                .font(.system(size: 11)).foregroundStyle(Theme.textMuted)
            Spacer()
            if !vm.accessibilityGranted {
                Button("Grant") { vm.grantAccessibility() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.purple)
            }
        }
        .padding(.leading, 28)
    }

    // MARK: Shortcut

    private var shortcutSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Shortcut")
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Recording shortcut").font(.system(size: 13)).foregroundStyle(Theme.textPrimary)
                        Spacer()
                        Button { vm.recordingHotkey ? vm.stopRecordingHotkey() : vm.startRecordingHotkey() } label: {
                            Text(vm.recordingHotkey ? "Press keys…" : vm.draft.hotkey.displayString)
                                .font(Theme.mono(12, .semibold))
                                .foregroundStyle(vm.recordingHotkey ? Theme.purple : Theme.textPrimary)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.bg))
                                .overlay(RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(vm.recordingHotkey ? Theme.purple : Theme.border, lineWidth: 1))
                        }.buttonStyle(.plain)
                    }
                    Divider().background(Theme.border)
                    if vm.draft.voiceCommands {
                        CheckRow(label: "Legacy Hermes voice commands (⌥W)", isOn: $vm.draft.voiceCommands,
                                 subtitle: "Sends commands to Hermes. Turning this off retires the shortcut.")
                    }
                    CheckRow(label: "Push-to-talk", isOn: $vm.draft.pushToTalk,
                             subtitle: "Hold the key to record, release to stop (vs. press to toggle)")
                }
            }
        }
    }
}

/// A radio row for picking the Prompting model — name, optional Recommended badge,
/// and a one-line descriptor. No download/size (these are cloud models).
private struct PromptingModelRow: View {
    let model: PromptingModel
    @Binding var selectedId: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: selectedId == model.id ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 15))
                .foregroundStyle(selectedId == model.id ? Theme.purple : Theme.textFaint)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.displayName).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    if model.recommended { Pill(text: "Recommended", color: Theme.green) }
                }
                Text(model.detail).font(.system(size: 11)).foregroundStyle(Theme.textMuted)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture { selectedId = model.id }
    }
}


private struct UpdateSection: View {
    @State private var update: UpdateInfo?
    @State private var checking = false
    @State private var checked = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Setup and updates")
            HStack {
                Text("Talkty " + UpdateService().currentVersion)
                Spacer()
                if let update, let link = URL(string: update.downloadURL) {
                    Link("Download " + update.latestVersion, destination: link)
                } else {
                    Button(checking ? "Checking…" : "Check for updates") {
                        checking = true
                        Task {
                            update = await UpdateService().checkForUpdates()
                            checking = false
                            checked = true
                        }
                    }.disabled(checking)
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
            if checked && update == nil { Text("No newer version found.").foregroundStyle(Theme.textMuted) }
        }.font(.system(size: 12)).foregroundStyle(Theme.textPrimary)
    }
}
