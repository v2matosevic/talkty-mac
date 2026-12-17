import Foundation
import CryptoKit
import Combine

/// Encrypted history, newest first. Starred entries are exempt from the cap.
/// Main-actor: entries backs UI lists and every caller (dictation finish, view
/// models, app delegate) already lives there; disk writes hop to ioQueue internally.
@MainActor
public final class HistoryStore: ObservableObject {
    @Published public private(set) var entries: [HistoryEntry]
    private let url: URL
    private let key: @Sendable (Bool) throws -> SymmetricKey
    private var canWrite = true
    @Published public private(set) var persistenceError = false
    @Published public private(set) var learned: [String] = []
    private let encoder = JSONEncoder()   // reused; only ever touched on ioQueue
    /// Persistence runs off the caller's thread: add() fires on the main actor at
    /// the end of every dictation and the in-memory array is the source of truth.
    private let ioQueue = DispatchQueue(label: "hr.version2.talkty.history", qos: .utility)

    public convenience init() {
        self.init(url: AppPaths.historyFile, key: { create in
            try KeychainService.storageKey(account: "history-v2", create: create)
        })
    }

    public init(url: URL, key: @escaping @Sendable (Bool) throws -> SymmetricKey) {
        self.url = url
        self.key = key
        entries = []
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let bytes = try Data(contentsOf: url)
            let data: Data
            if bytes.starts(with: Self.magic) {
                let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(Self.magic.count))
                data = try AES.GCM.open(box, using: key(false))
            } else {
                data = bytes // read a 1.x profile without rewriting it at launch
            }
            entries = Self.retained(try JSONDecoder().decode([HistoryEntry].self, from: data))
            learned = Spelling.learn(entries)
        } catch {
            // Never replace a locked or malformed archive with an empty list.
            canWrite = false
            persistenceError = true
            Log.warning("History unavailable. New entries are in memory only.")
        }
    }

    private static let magic = Data("TalktyHistory2\n".utf8)
    static func retained(_ items: [HistoryEntry]) -> [HistoryEntry] {
        var ordinary = 0
        return items.filter {
            if $0.isStarred { return true }
            ordinary += 1
            return ordinary <= Constants.maxHistoryEntries
        }
    }

    public func add(_ entry: HistoryEntry, completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        entries = Self.retained([entry] + entries)
        save(completion: completion)
    }

    public func toggleStar(id: UUID) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].starred = !entries[i].isStarred
        entries = Self.retained(entries)
        save()
    }

    public func remove(id: UUID) {
        entries.removeAll { $0.id == id }
        save()
    }

    public func clearUnstarred() {
        entries.removeAll { !$0.isStarred }
        save()
    }

    public func clear() {
        entries = []
        save()
    }

    private func save(completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        learned = Spelling.learn(entries)
        guard canWrite else { completion?(false); return }
        let snapshot = entries
        let header = Self.magic
        ioQueue.async { [weak self, encoder, url, key] in
            do {
                let data = try encoder.encode(snapshot)
                guard let sealed = try AES.GCM.seal(data, using: key(true)).combined else {
                    throw KeychainService.StorageFailure.keyUnavailable
                }
                try (header + sealed).write(to: url, options: .atomic)
                Task { @MainActor [weak self] in self?.persistenceError = false; completion?(true) }
            } catch {
                Task { @MainActor [weak self] in self?.persistenceError = true; completion?(false) }
                Log.error("Failed to save history: \(error)")
            }
        }
    }

    /// Drain any pending write. Call before _exit(0) at quit so the last take's
    /// entry isn't lost.
    public func flush() {
        ioQueue.sync {}
    }
}
