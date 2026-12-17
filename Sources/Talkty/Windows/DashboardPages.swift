import SwiftUI
import TalktyKit

extension SettingsViewModel {
    func choose(_ model: ModelSpec) {
        guard model.isDownloaded, !model.isCloud || hasStoredKey else { return }
        change { $0.modelId = model.id }
    }

    func correct(_ from: String, to: String) {
        change { settings in
            var rules = settings.textReplacements ?? [:]
            rules = rules.filter { $0.key.caseInsensitiveCompare(from) != .orderedSame }
            rules[from] = to
            settings.textReplacements = rules
            settings.useCustomVocabulary = true
        }
    }
}

struct ModelsPage: View {
    @ObservedObject var state: AppState
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var models: ModelManager
    @State private var online = false

    private var catalog: [ModelSpec] {
        online ? ModelCatalog.cloudModels : ModelCatalog.localModels
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                ForEach([false, true], id: \.self) { cloud in
                    Button { online = cloud } label: {
                        Text(cloud ? "Cloud" : "On this Mac")
                            .font(.system(size: 12, weight: .semibold)).frame(width: 105, height: 34)
                            .foregroundStyle(online == cloud ? Theme.bg : Theme.textPrimary)
                            .background(online == cloud ? Theme.textPrimary : Theme.card, in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain)
                }
                Spacer()
                Picker("Language", selection: Binding(get: {
                    vm.draft.autoDetectLanguage ? "auto" : vm.draft.language
                }, set: { code in
                    vm.change { $0.language = code; $0.autoDetectLanguage = code == "auto" }
                })) {
                    ForEach(Languages.all) { language in Text(language.name).tag(language.code) }
                }.labelsHidden().frame(maxWidth: 140)
            }
            HStack {
                Text(online ? (vm.hasStoredKey ? "Paid audio requests via OpenRouter" : "Add your OpenRouter key in Settings.")
                            : "Offline  ·  Audio stays on this Mac")
                Spacer()
                if !online {
                    Button { vm.openModelsFolder() } label: { Image(systemName: "folder") }
                        .buttonStyle(.plain).help("Open models folder")
                }
            }.foregroundStyle(Theme.textMuted).font(.system(size: 12))
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(catalog) { spec in
                        row(spec)
                    }
                }
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 19)
        .onAppear { online = vm.draft.model.isCloud }
        .onChange(of: models.downloadedIDs) { before, after in
            let id = vm.draft.modelId
            if !before.contains(id) && after.contains(id) && !state.modelLoaded { vm.choose(vm.draft.model) }
        }
    }

    private func row(_ spec: ModelSpec) -> some View {
        let selected = state.applied.modelId == spec.id
        let available = spec.isCloud ? vm.hasStoredKey : models.isDownloaded(spec.id)
        return HStack(spacing: 12) {
            Button {
                if available { vm.choose(spec) }
                else if !spec.isCloud { models.download(spec) }
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(selected ? Theme.textPrimary : Theme.textFaint)
                        .font(.system(size: 16))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(spec.displayName).font(.system(size: 14, weight: .semibold))
                        Text(spec.isCloud ? spec.detail : "\(spec.detail)  ·  \(spec.sizeDisplay)")
                            .font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(state.busy || (!available && spec.isCloud) || models.isDownloading(spec.id))
            if !available && !spec.isCloud {
                download(spec)
            } else if selected {
                if state.preparing { ProgressView().controlSize(.small) }
                else if state.sleeping { Text("Idle").foregroundStyle(Theme.textMuted) }
                else if state.modelLoaded, let time = state.preparationTime {
                    Text("\(Int(time * 1000)) ms").font(Theme.mono(10)).foregroundStyle(Theme.green)
                        .help("Time to prepare the model")
                } else if !state.modelLoaded { Text("Unavailable").foregroundStyle(Theme.orange) }
            } else if !spec.isCloud {
                Image(systemName: "checkmark").foregroundStyle(Theme.textMuted)
            }
        }
        .padding(.horizontal, 13).frame(minHeight: 60)
        .background(selected ? Theme.card : .clear, in: RoundedRectangle(cornerRadius: 11))
    }

    @ViewBuilder private func download(_ spec: ModelSpec) -> some View {
        switch models.states[spec.id] {
        case .downloading(let progress):
            ProgressView(value: progress.fraction).frame(width: 60)
            Button { models.cancel(spec.id) } label: { Image(systemName: "xmark.circle") }
                .buttonStyle(.plain).help("Cancel download")
        case .failed(let reason):
            Button("Retry") { models.download(spec) }.foregroundStyle(Theme.orange).help(reason)
        default:
            Button("Download") { models.download(spec) }.controlSize(.small)
        }
    }
}

struct WordsPage: View {
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var history: HistoryStore
    @State private var tab = "Hints"
    @State private var input = ""
    @State private var output = ""
    @State private var editingAll = false
    @State private var showBuiltIns = false
    private var terms: [String] { vm.draft.customVocabulary ?? [] }
    private var defaults: Set<String> { Set(DefaultVocabulary.codingTerms) }
    private var personal: [String] {
        let starter = defaults
        return terms.filter { !starter.contains($0) || vm.draft.priorityHints.contains($0) }
    }
    private var from: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var to: String { output.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 18) {
                ForEach(["Hints", "Replacements", "Learned"], id: \.self) { item in
                    Button { tab = item; input = ""; output = "" } label: {
                        Text(item).font(.system(size: 12, weight: item == tab ? .semibold : .regular))
                            .foregroundStyle(item == tab ? Theme.textPrimary : Theme.textMuted)
                            .padding(.vertical, 9)
                            .overlay(alignment: .bottom) {
                                if item == tab { Rectangle().fill(Theme.textPrimary).frame(height: 2) }
                            }
                    }.buttonStyle(.plain)
                }
                Spacer()
                Toggle("Vocabulary", isOn: Binding(get: { vm.draft.useCustomVocabulary },
                    set: { on in vm.change { $0.useCustomVocabulary = on } }))
                    .toggleStyle(.switch).controlSize(.small)
            }
            if tab == "Learned" { learned }
            else {
                HStack {
                    TextField(tab == "Hints" ? "Find or add a spelling" : "Heard", text: $input)
                        .onSubmit { add() }
                    if tab == "Replacements" {
                        Image(systemName: "arrow.right").foregroundStyle(Theme.textMuted)
                        TextField("Replace with", text: $output).onSubmit { add() }
                    }
                    Button { add() } label: { Image(systemName: "plus").frame(width: 24) }
                        .buttonStyle(.plain).disabled(from.isEmpty || (tab != "Hints" && to.isEmpty))
                        .help("Add spelling")
                }.textFieldStyle(.plain).padding(12).background(Theme.card, in: RoundedRectangle(cornerRadius: 9))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if tab == "Hints" {
                            ForEach(personal.filter(matches), id: \.self) { term in word(term) }
                            if input.isEmpty {
                                Text("Quick add").font(.caption).foregroundStyle(Theme.textMuted).padding(.vertical, 12)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 113))], spacing: 8) {
                                    ForEach(Spelling.suggestions.filter { !personal.contains($0) }, id: \.self) { term in
                                        Button { insert(term) } label: {
                                            Label(term, systemImage: "plus").font(.system(size: 12))
                                                .frame(maxWidth: .infinity, minHeight: 34)
                                                .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                            if showBuiltIns || !input.isEmpty {
                                ForEach(terms.filter { defaults.contains($0) && !vm.draft.priorityHints.contains($0) && matches($0) }, id: \.self) { term in word(term) }
                            }
                        } else {
                            let rules = vm.draft.textReplacements ?? [:]
                            ForEach(rules.keys.sorted().filter(matches), id: \.self) { key in
                                word(key, replacement: rules[key])
                            }
                        }
                    }
                }
                HStack {
                    Button("Edit all") { editingAll = true }
                    Spacer()
                    if tab == "Hints" {
                        Button(showBuiltIns ? "Hide built-in" : "Show \(terms.count - personal.count) built-in") {
                            showBuiltIns.toggle()
                        }.buttonStyle(.plain).foregroundStyle(Theme.textMuted)
                    }
                }
            }
        }.padding(22)
        .sheet(isPresented: $editingAll) { WordEditor(vm: vm) }
    }

    private func matches(_ text: String) -> Bool { from.isEmpty || text.localizedCaseInsensitiveContains(from) }

    private func word(_ key: String, replacement: String? = nil) -> some View {
        HStack {
            Text(key).lineLimit(1)
            if let replacement {
                Image(systemName: "arrow.right").foregroundStyle(Theme.textMuted)
                Text(replacement).lineLimit(1)
            }
            Spacer()
            Button {
                vm.change {
                    if replacement == nil {
                        $0.customVocabulary?.removeAll { $0 == key }
                        $0.priorityHints.removeAll { $0 == key }
                    }
                    else { $0.textReplacements?[key] = nil }
                }
            } label: { Image(systemName: "minus.circle").foregroundStyle(Theme.textMuted) }
                .buttonStyle(.plain).help("Remove")
        }.frame(height: 40).overlay(alignment: .bottom) { Divider() }
    }

    private var learned: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Learn capitalization from recent history", isOn: Binding(get: { vm.draft.learnSpelling },
                set: { learn in vm.change { $0.learnSpelling = learn } }))
            Text("Repeated spellings from the last 50 results stay on this Mac. They’re never sent as hints.")
                .font(.caption).foregroundStyle(Theme.textMuted)
            ScrollView {
                ForEach(history.learned, id: \.self) { word in
                    HStack {
                        Text(word)
                        Spacer()
                        let suppressed = vm.draft.suppressedSpellings.contains(word)
                        Button(suppressed ? "Restore" : "Ignore") {
                            vm.change {
                                if suppressed { $0.suppressedSpellings.removeAll { $0 == word } }
                                else { $0.suppressedSpellings.append(word) }
                            }
                        }
                    }.frame(height: 34)
                }
                if history.learned.isEmpty { Text("No repeated spellings yet.").foregroundStyle(Theme.textMuted) }
            }
        }
    }

    private func insert(_ term: String) {
        let list = [term] + terms.filter { $0.caseInsensitiveCompare(term) != .orderedSame }
        vm.change {
            $0.customVocabulary = list
            if defaults.contains(term), !$0.priorityHints.contains(term) { $0.priorityHints.append(term) }
            $0.useCustomVocabulary = true
        }
    }

    private func add() {
        guard !from.isEmpty else { return }
        if tab == "Hints" { insert(from) }
        else if !to.isEmpty { vm.correct(from, to: to) }
        else { return }
        input = ""
        output = ""
    }
}

private struct WordEditor: View {
    @ObservedObject var vm: SettingsViewModel
    @Environment(\.dismiss) var dismiss
    @State private var terms = ""
    @State private var rules = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Hints separated by commas").font(.headline)
            TextEditor(text: $terms)
            Text("Replacements, one per line").font(.headline)
            Text("Example   post gres => PostgreSQL").font(.caption)
            TextEditor(text: $rules)
            HStack {
                Button("Use defaults") {
                    terms = DefaultVocabulary.codingTerms.joined(separator: ", ")
                    rules = ReplacementRules.format(DefaultVocabulary.defaultReplacements)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    var seen = Set<String>()
                    let list = terms.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
                    vm.change {
                        $0.customVocabulary = list
                        $0.priorityHints.removeAll { !list.contains($0) }
                        $0.textReplacements = ReplacementRules.parse(rules)
                    }
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 440, height: 470).background(Theme.bg)
        .onAppear { terms = vm.vocabularyText; rules = vm.replacementsText }
    }
}

struct EntryDetail: View {
    let entry: HistoryEntry
    @ObservedObject var vm: SettingsViewModel
    let onCopy: () -> Void
    @Environment(\.dismiss) var dismiss
    @State private var from = ""
    @State private var to = ""
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(entry.modelName ?? "Dictation").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let delay = entry.stopToText {
                Text("Stop to text \(Int(delay * 1000)) ms  ·  Recognition \(Int(entry.durationSeconds * 1000)) ms"
                    + (entry.reused == true ? "  ·  Early" : "") + (entry.retried == true ? "  ·  Retried" : ""))
                    .font(.caption).foregroundStyle(Theme.textMuted)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    block("Result", entry.text, onCopy)
                    if let raw = entry.rawTranscription, raw != entry.spoken {
                        block("Before prompting", raw) { _ = ClipboardService().setText(raw) }
                    }
                    if entry.spoken != entry.text {
                        block("Original", entry.spoken) { _ = ClipboardService().setText(entry.spoken) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Text("Spelling").font(.headline)
            HStack {
                TextField("Heard", text: $from)
                Image(systemName: "arrow.right")
                TextField("Correct spelling", text: $to)
            }
            HStack {
                Text(saved ? "Saved in Words." : "Applies to future dictations.").font(.caption)
                Spacer()
                Button("Save correction") {
                    vm.correct(from.trimmingCharacters(in: .whitespacesAndNewlines), to: to.trimmingCharacters(in: .whitespacesAndNewlines))
                    saved = true
                    from = ""
                    to = ""
                }.disabled(from.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                           to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).frame(width: 424, height: 425).background(Theme.bg).foregroundStyle(Theme.textPrimary)
    }

    private func block(_ title: String, _ text: String, _ copy: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.caption).foregroundStyle(Theme.textMuted)
                Spacer()
                Button("Copy", action: copy)
            }
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct RetryRow: View {
    let item: RetryTake
    @ObservedObject var state: AppState
    @State private var confirm = false
    var body: some View {
        HStack {
            Text(item.cloud ? ModelCatalog.spec(for: item.modelID).displayName : "Memory only")
            Text("\(item.samples.count / 16000)s")
            Spacer()
            let model = state.applied.model
            Button(model.isCloud ? "Retry online…" : "Retry locally") {
                if model.isCloud { confirm = true } else { state.retry?(item) }
            }.disabled(!item.permits(model) || !state.modelLoaded || state.busy)
                .help(item.permits(model) ? "Save to History without pasting" : "Select a local model or the original cloud model")
            Button("Discard") { state.discard?(item) }.disabled(state.busy)
        }
        .alert("Retry with \(state.applied.model.displayName)?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Retry") { state.retry?(item) }
        } message: { Text("This uploads the audio again and can incur a charge. The result goes only to History.") }
    }
}
