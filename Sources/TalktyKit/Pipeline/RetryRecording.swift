import Foundation

/// One in-memory retry slot. Deliberately not Codable or part of HistoryEntry.
public struct RetryRecording: Sendable {
    public let take: RawTake
    public let model: ModelSpec
    public let seconds: Double

    public init(take: RawTake, model: ModelSpec) {
        self.take = take
        self.model = model
        self.seconds = Double(take.samples.count) / max(1, take.sampleRate)
    }

    /// An offline take must never be uploaded by switching the model in Settings.
    /// A cloud retry needs the same provider, or a switch to local recognition.
    public func permits(_ selected: ModelSpec) -> Bool {
        !selected.isCloud || (model.isCloud && selected.id == model.id)
    }

    public func unusuallyShort(_ text: String) -> Bool {
        seconds >= 15 && text.count <= 15
    }
}
