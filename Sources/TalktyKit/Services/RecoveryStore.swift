import Foundation
import CryptoKit

/// Local audio never crosses the network or survives quit. One separate cloud
/// slot can survive restart, encrypted with a device-only Keychain key.
public struct RetryTake: Sendable, Identifiable {
    public let id: UUID
    public let modelID: String
    public let created: Date
    public let samples: [Float]
    public var cloud: Bool { ModelCatalog.spec(for: modelID).isCloud }

    public init(samples: [Float], modelID: String, created: Date = Date(), id: UUID = UUID()) {
        self.id = id
        self.samples = samples
        self.modelID = modelID
        self.created = created
    }

    public func permits(_ model: ModelSpec) -> Bool {
        !model.isCloud || (cloud && model.id == modelID)
    }
}

public actor RecoveryStore {
    private struct Audio: Codable {
        let id: UUID
        let date: Date
        let model: String
        let pcm: Data
    }

    private let url: URL
    private let key: @Sendable (Bool) throws -> SymmetricKey
    public static let shared = RecoveryStore(url: AppPaths.supportDir.appendingPathComponent("cloud-retry.dat")) {
        try KeychainService.storageKey(account: "cloud-retry-v2", create: $0)
    }

    init(url: URL, key: @escaping @Sendable (Bool) throws -> SymmetricKey) {
        self.url = url
        self.key = key
    }

    public func save(_ take: RetryTake) throws {
        guard take.cloud else { return }
        let record = Audio(id: take.id, date: take.created, model: take.modelID,
                           pcm: take.samples.withUnsafeBytes { Data($0) })
        let bytes = try PropertyListEncoder().encode(record)
        guard let bytes = try AES.GCM.seal(bytes, using: key(true)).combined else {
            throw CocoaError(.fileWriteUnknown)
        }
        try bytes.write(to: url, options: .atomic)
    }

    public func load() throws -> RetryTake? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
        let bytes = try AES.GCM.open(box, using: key(false))
        let audio = try PropertyListDecoder().decode(Audio.self, from: bytes)
        guard ModelCatalog.spec(for: audio.model).isCloud, !audio.pcm.isEmpty,
              audio.pcm.count % MemoryLayout<Float>.size == 0 else { throw CocoaError(.fileReadCorruptFile) }
        var samples = [Float](repeating: 0, count: audio.pcm.count / MemoryLayout<Float>.size)
        _ = samples.withUnsafeMutableBytes { audio.pcm.copyBytes(to: $0) }
        return RetryTake(samples: samples, modelID: audio.model, created: audio.date, id: audio.id)
    }

    public func discard(id: UUID) throws {
        guard try load()?.id == id else { return }
        try FileManager.default.removeItem(at: url)
    }
}
