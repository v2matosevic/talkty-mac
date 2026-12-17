import SwiftUI
import TalktyKit

struct OverlayView: View {
    @ObservedObject var state: AppState
    var body: some View {
        Group {
            if state.busy {
                HStack(spacing: 10) {
                    if state.commandMode { Image(systemName: "bolt.fill").foregroundStyle(Theme.orange) }
                    Text(state.elapsedDisplay).font(Theme.mono(12, .semibold)).foregroundStyle(Theme.textPrimary)
                    if state.recordingState == .listening {
                        SignalBars(meter: state.meter).frame(width: 51, height: 19)
                    } else {
                        ProcessingBars().frame(width: 51, height: 19)
                    }
                }
                .frame(minWidth: 122, minHeight: 34)
                .overlay(alignment: .trailing) {
                    PromptToggle(state: state).offset(x: 25)
                }
            } else {
                Text(state.statusText).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(state.recordingState == .failed ? Theme.orange : Theme.green)
                    .multilineTextAlignment(.center).lineLimit(2).frame(maxWidth: 190)
                    .padding(.horizontal, 12).padding(.vertical, 9)
            }
        }
        .background(Theme.bg.opacity(0.97), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14)))
        .help(state.recordingState == .listening ? "Esc cancels" : state.statusText)
    }
}

/// A short history of microphone peaks, with no animation clock when idle.
struct SignalBars: View {
    @ObservedObject var meter: Meter
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<11, id: \.self) { i in
                Capsule().fill(Theme.textPrimary).frame(width: 2.5,
                    height: 3 + CGFloat(min(1, sqrt(meter.peaks[i]) * 1.65)) * 16)
            }
        }
        .animation(reduceMotion ? nil : .linear(duration: 0.075), value: meter.peaks)
        .accessibilityLabel("Microphone level")
    }
}

struct ProcessingBars: View {
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State private var pulse = false
    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<5, id: \.self) { i in
                Capsule().fill(Theme.purple).frame(width: 3, height: 18)
                    .scaleEffect(x: 1, y: reduceMotion ? 0.7 : (pulse ? 1 : 0.3))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.4).repeatForever()
                        .delay(Double(i) * 0.09), value: pulse)
            }
        }
        .onAppear { pulse = true }
        .accessibilityLabel("Processing")
    }
}

private struct PromptToggle: View {
    @ObservedObject var state: AppState

    /// Only meaningful while a take is in progress (you arm it before stopping).
    private var togglable: Bool {
        !state.commandMode && state.recordingState == .listening
    }
    private var revealed: Bool { togglable && (state.overlayHovering || state.promptingMode) }

    var body: some View {
        Button {
            state.promptingMode.toggle()
        } label: {
            Image(systemName: "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(state.promptingMode ? Theme.purple : Theme.textMuted)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Prompting: turn this dictation into a structured prompt for a coding AI agent")
        .padding(3).background(Theme.card, in: Circle())
        .opacity(revealed ? 1 : 0)
        .allowsHitTesting(revealed)
        // Reserve the 18pt slot for the whole take (so revealing on hover never shifts
        // the pill under the cursor), but collapse it entirely outside a take so plain
        // dictation has no empty gap on the right.
        .frame(width: togglable ? 24 : 0, height: 24)
        .clipped()
        .animation(.easeInOut(duration: 0.15), value: revealed)
    }
}
