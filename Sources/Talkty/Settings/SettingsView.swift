import SwiftUI
import TalktyKit

struct SettingsView: View {
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var models: ModelManager
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                SettingsSections(vm: vm, models: models).padding(20)
            }
            footer
        }
        .frame(width: 440, height: 720)
        .background(Theme.bg)
        .onAppear { models.refresh(); vm.startPermissionWatch() }
    }

    private var header: some View {
        HStack {
            Text("Settings").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.textPrimary)
            Spacer()
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Theme.bg)
    }

    private var footer: some View {
        HStack {
            let conflict = vm.draft.voiceCommands && vm.draft.hotkey == HotkeyConfig(keyCode: 13, modifiers: .option)
            if conflict {
                Text("Choose a different dictation shortcut. ⌥W runs commands.")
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

/// The scrollable section stack (separated so it renders without a ScrollView).
struct SettingsSections: View {
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var models: ModelManager

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            modelSection
            cloudSection
            promptingSection
            microphoneSection
            languageSection
            behaviorSection
            vocabularySection
            shortcutSection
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
                    Text("Uses your OpenRouter key (above). If a model is unavailable, Talkty falls back to the others automatically — your dictation is never lost.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Models

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Model")
            ForEach(ModelTier.localTiers, id: \.self) { tier in
                let specs = ModelCatalog.models(in: tier)
                if !specs.isEmpty {
                    Text(tier.title).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textMuted)
                    Card {
                        VStack(spacing: 0) {
                            ForEach(Array(specs.enumerated()), id: \.element.id) { idx, spec in
                                ModelRow(spec: spec, selectedId: $vm.draft.modelId, models: models)
                                if idx < specs.count - 1 {
                                    Divider().background(Theme.border).padding(.vertical, 8)
                                }
                            }
                        }
                    }
                }
            }
            Button("Open models folder") { vm.openModelsFolder() }
                .buttonStyle(.plain)
                .font(.system(size: 11)).foregroundStyle(Theme.purple)
        }
    }

    // MARK: Cloud (OpenRouter)

    /// Opt-in online transcription + the key that also powers Prompting. Local Whisper
    /// stays the private, offline default; nothing here sends audio unless a cloud model
    /// is selected.
    private var cloudSection: some View {
        let cloud = ModelCatalog.cloudModels
        return VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Cloud (OpenRouter)")
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(cloud.enumerated()), id: \.element.id) { idx, spec in
                        ModelRow(spec: spec, selectedId: $vm.draft.modelId, models: models)
                        if idx < cloud.count - 1 {
                            Divider().background(Theme.border).padding(.vertical, 8)
                        }
                    }
                    Divider().background(Theme.border).padding(.vertical, 12)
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
                    Text("Stored in your macOS Keychain — never in settings. Get a key at openrouter.ai/keys. Cloud models send audio to OpenRouter and cost per use; local models stay fully offline. The same key powers Prompting (the ✦ toggle on the recording pill).")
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
                            Text("System-wide input level — the same slider as System Settings → Sound.")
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

    // MARK: Language

    private var languageSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Language")
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("", selection: $vm.draft.language) {
                        ForEach(Languages.all) { lang in Text(lang.name).tag(lang.code) }
                    }.labelsHidden().pickerStyle(.menu).tint(Theme.textPrimary)
                    if !ModelCatalog.spec(for: vm.draft.modelId).multilingual {
                        Text("The selected model is English-only; transcription uses English.")
                            .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                    }
                }
            }
        }
    }

    // MARK: Behavior

    private var behaviorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Behavior")
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    CheckRow(label: "Copy to clipboard", isOn: $vm.draft.copyToClipboard)
                    CheckRow(label: "Auto-paste at cursor", isOn: $vm.draft.autoPaste,
                             subtitle: "Pastes your text at the cursor in any app")
                    if vm.draft.autoPaste { accessibilityStatus }
                    CheckRow(label: "Show notification", isOn: $vm.draft.showNotification)
                    CheckRow(label: "Sound feedback", isOn: $vm.draft.soundFeedback,
                             subtitle: "Subtle start/done cues while dictating")
                    CheckRow(label: "Launch at login", isOn: $vm.draft.launchAtLogin,
                             subtitle: "Start Talkty automatically when you log in")
                    CheckRow(label: "Lower volume while recording", isOn: $vm.draft.duckVolumeWhileRecording,
                             subtitle: "Dims music/other audio so your voice is captured cleanly")
                    if vm.draft.duckVolumeWhileRecording {
                        HStack {
                            Text("Lower other audio to").font(.system(size: 12)).foregroundStyle(Theme.textMuted)
                            Stepper(value: $vm.draft.volumeDuckLevel, in: 0.05...1.0, step: 0.05) {
                                Text("\(Int(vm.draft.volumeDuckLevel * 100))%")
                                    .font(Theme.mono(12)).foregroundStyle(Theme.textPrimary)
                            }
                        }
                        .padding(.leading, 28)
                    }
                    Divider().background(Theme.border)
                    CheckRow(label: "Metal GPU acceleration", isOn: $vm.draft.useGPU,
                             subtitle: "Recommended on Apple Silicon")
                    if vm.draft.model.isCloud {
                        CheckRow(label: "Start cloud transcription during pauses", isOn: $vm.draft.earlyCloudTranscription,
                                 subtitle: "May upload audio before you stop, even if you cancel. Can cost one extra request per take.")
                    } else {
                        CheckRow(label: "Higher accuracy (beam search)", isOn: $vm.draft.enhancedDecoding,
                                 subtitle: "Compares five alternatives locally. May catch more details and takes longer.")
                    }
                    CheckRow(label: "Free memory when idle", isOn: $vm.draft.unloadModelWhenIdle,
                             subtitle: "Unloads the model after 15 minutes without dictation; it reloads while you speak")
                }
            }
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

    // MARK: Vocabulary

    private var vocabularySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Vocabulary")
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    CheckRow(label: "Use custom vocabulary", isOn: $vm.draft.useCustomVocabulary,
                             subtitle: "Biases Whisper toward your terms")
                    if vm.draft.useCustomVocabulary {
                        Text("Terms (comma-separated)").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                        TextEditor(text: $vm.vocabularyText)
                            .font(.system(size: 12)).foregroundStyle(Theme.textPrimary)
                            .scrollContentBackground(.hidden)
                            .frame(height: 70)
                            .padding(6)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bg))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border, lineWidth: 1))
                        Text("Replacements (one per line: misheard => correct)").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                        TextEditor(text: $vm.replacementsText)
                            .font(Theme.mono(11)).foregroundStyle(Theme.textPrimary)
                            .scrollContentBackground(.hidden)
                            .frame(height: 110)
                            .padding(6)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bg))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border, lineWidth: 1))
                        HStack {
                            Text("\(vm.replacementCount) replacements. Matching is case-insensitive on whole words.")
                                .font(.system(size: 11)).foregroundStyle(Theme.textFaint)
                            Spacer()
                            Button("Reset to defaults") { vm.resetVocabulary() }
                                .buttonStyle(.plain)
                                .font(.system(size: 11)).foregroundStyle(Theme.purple)
                        }
                    }
                }
            }
        }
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
                    CheckRow(label: "Hermes voice commands (⌥W)", isOn: $vm.draft.voiceCommands,
                             subtitle: "Press once to start and again to stop. Sends text to the local Hermes voice service, which can run actions. Never pastes.")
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

/// A single model row: name, badges, size, and a select/download/progress control.
private struct ModelRow: View {
    let spec: ModelSpec
    @Binding var selectedId: String
    @ObservedObject var models: ModelManager

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: selectedId == spec.id ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 15))
                .foregroundStyle(selectedId == spec.id ? Theme.purple : Theme.textFaint)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(spec.displayName).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    if spec.recommended { Pill(text: "Recommended", color: Theme.green) }
                    if spec.multilingual && !spec.isCloud { Pill(text: "Multilingual", color: Theme.purple) }
                }
                Text("\(spec.detail)  ·  \(spec.sizeDisplay)").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
            }
            Spacer()
            control
        }
        .contentShape(Rectangle())
        // Cloud profiles are always selectable (no download); local needs the file present.
        .onTapGesture { if spec.isCloud || models.isDownloaded(spec.id) { selectedId = spec.id } }
    }

    @ViewBuilder private var control: some View {
        if spec.isCloud {
            Pill(text: "Cloud", color: Theme.purple)
        } else {
            switch models.states[spec.id] {
            case .downloading(let p):
                VStack(alignment: .trailing, spacing: 3) {
                    LevelBar(fraction: p.fraction, color: Theme.purple, height: 5).frame(width: 70)
                    Text("\(Int(p.fraction * 100))%").font(Theme.mono(10)).foregroundStyle(Theme.textMuted)
                }
                Button { models.cancel(spec.id) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.textFaint)
                }.buttonStyle(.plain)
            default:
                if models.isDownloaded(spec.id) {
                    Pill(text: "Downloaded", color: Theme.green)
                } else {
                    Button { models.download(spec) } label: {
                        Image(systemName: "arrow.down.circle").font(.system(size: 16)).foregroundStyle(Theme.purple)
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}
