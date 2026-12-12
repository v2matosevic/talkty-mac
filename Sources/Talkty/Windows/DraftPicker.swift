import SwiftUI
import TalktyKit

extension AppSettings {
    var outputName: String {
        if autoPaste { return "Paste at cursor" }
        return copyToClipboard ? "Clipboard" : "History only"
    }
    var outputHint: String {
        if autoPaste { return copyToClipboard ? "Also copy to the clipboard" : "Restore the clipboard after pasting" }
        return copyToClipboard ? "Paste manually with ⌘V" : "No automatic copy or paste"
    }
}

struct DraftPicker: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [DraftDestination] = []
    @State private var pending: [DraftSubmission] = []
    @State private var unavailable = false
    @State private var message = ""
    @State private var busy = false
    @State private var discard: DraftSubmission?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Dictation destination").font(.headline)
                Spacer()
                Button("Refresh") { Task { await refresh() } }.disabled(busy)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            choice(nil)
            Text("ADE drafts").font(.headline)
            Text("Add the whole take to a draft for review. Only you can send it from ADE.")
                .foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if choices.isEmpty {
                        Text(unavailable ? "Open Hephaestus with capture support, then refresh."
                             : busy ? "Checking ADE…" : "No open agent drafts.")
                            .foregroundStyle(Theme.textMuted)
                    }
                    ForEach(choices, id: \.self) { choice($0) }
                    if !pending.isEmpty {
                        Divider()
                        Text("Saved for retry").font(.headline)
                        Text("Retry keeps the original destination. Discard only removes the saved copy.")
                            .foregroundStyle(Theme.textMuted)
                        ForEach(pending) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.destination.label).fontWeight(.medium)
                                Text(item.text).lineLimit(2).foregroundStyle(Theme.textMuted)
                                HStack {
                                    Button("Retry") { Task { await resolve(item, remove: false) } }
                                    Button("Discard…") { discard = item }
                                }.disabled(busy)
                            }.padding(.vertical, 4)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !message.isEmpty { Text(message).foregroundStyle(Theme.orange) }
        }
        .padding(20).frame(width: 414, height: 440)
        .foregroundStyle(Theme.textPrimary).background(Theme.bg).preferredColorScheme(.dark)
        .task { await refresh() }
        .alert("Discard this saved copy?", isPresented: Binding(get: { discard != nil },
            set: { if !$0 { discard = nil } }), presenting: discard) { item in
            Button("Discard", role: .destructive) { Task { await resolve(item, remove: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { item in Text(item.destination.label) }
    }

    private func choice(_ destination: DraftDestination?) -> some View {
        Button {
            state.destination = destination
            dismiss()
        } label: {
            HStack {
                Image(systemName: destination == nil ? "text.cursor" : "square.and.pencil")
                Text(destination?.label ?? state.applied.outputName).multilineTextAlignment(.leading)
                Spacer()
                if destination == state.destination { Image(systemName: "checkmark").foregroundStyle(Theme.green) }
            }
            .padding(12).background(Theme.card, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func refresh() async {
        busy = true
        message = ""
        await loadPending()
        do {
            choices = try await DraftOutbox.shared.destinations()
            unavailable = false
        } catch { choices = []; unavailable = true }
        busy = false
    }

    private func loadPending() async {
        do {
            let saved = try await DraftOutbox.shared.pending()
            pending = saved.items
            if saved.unreadable > 0 { message = "Some saved drafts could not be decrypted. They remain on this Mac." }
        } catch { message = "Couldn’t open saved drafts. Check Keychain access." }
    }

    private func resolve(_ item: DraftSubmission, remove: Bool) async {
        guard !busy else { return }
        busy = true
        message = ""
        do {
            if remove { try await DraftOutbox.shared.discard(id: item.id) }
            else if try await !DraftOutbox.shared.retry(id: item.id) {
                message = "Delivery still unverified. The draft stays saved."
            }
        } catch { message = "Couldn’t access the saved copy." }
        await loadPending()
        busy = false
    }
}
