import Foundation
import CryptoKit
import Security

/// Write before sending. Only a matching acceptance or an explicit discard
/// removes a pending draft. Retry never consults the current UI selection.
public actor DraftOutbox {
    public static let shared = DraftOutbox()
    private let folder: URL
    private let directory: URL
    private let session: URLSession
    private let key: @Sendable () throws -> SymmetricKey
    private var active = Set<String>()

    init(folder: URL = AppPaths.supportDir.appendingPathComponent("CaptureOutbox"),
         directory: URL = CompanionEndpoint.directory, session: URLSession = CompanionEndpoint.client,
         key: @escaping @Sendable () throws -> SymmetricKey = { try DraftOutbox.keychainKey() }) {
        self.folder = folder
        self.directory = directory
        self.session = session
        self.key = key
    }

    private enum Failure: Error { case keyUnavailable, invalidFile, busy }

    // Never replace an existing key on a password prompt, denial or read error.
    private static func keychainKey() throws -> SymmetricKey {
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "hr.version2.talkty",
            kSecAttrAccount as String: "draft-outbox-v1"
        ]
        var query = attributes
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            let newKey = SymmetricKey(size: .bits256)
            var add = attributes
            add[kSecValueData as String] = newKey.withUnsafeBytes { Data($0) }
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw Failure.keyUnavailable }
            return newKey
        }
        guard status == errSecSuccess, let bytes = item as? Data, bytes.count == 32 else { throw Failure.keyUnavailable }
        return SymmetricKey(data: bytes)
    }

    public func destinations() async throws -> [DraftDestination] {
        try await CompanionEndpoint.connect(.drafts, directory: directory, session: session).destinations()
    }

    private func file(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw Failure.invalidFile }
        return folder.appendingPathComponent(id + ".capture")
    }

    private func read(_ url: URL, using secret: SymmetricKey) throws -> DraftSubmission {
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
        let data = try AES.GCM.open(box, using: secret)
        let item = try JSONDecoder().decode(DraftSubmission.self, from: data)
        guard try file(item.id).lastPathComponent == url.lastPathComponent else { throw Failure.invalidFile }
        return item
    }

    public func pending() throws -> (items: [DraftSubmission], unreadable: Int) {
        guard FileManager.default.fileExists(atPath: folder.path) else { return ([], 0) }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "capture" }
        guard !files.isEmpty else { return ([], 0) }
        let secret = try key()
        let items = files.compactMap { try? read($0, using: secret) }
        return (items, files.count - items.count)
    }

    public func discard(id: String) throws {
        guard !active.contains(id) else { throw Failure.busy }
        try FileManager.default.removeItem(at: file(id))
    }

    public func retry(id: String) async throws -> Bool {
        let item = try read(file(id), using: key())
        return try await deliver(item)
    }

    public func stage(_ item: DraftSubmission) async throws -> Bool {
        let url = try file(item.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let sealed = try AES.GCM.seal(JSONEncoder().encode(item), using: key())
        guard let data = sealed.combined, !FileManager.default.fileExists(atPath: url.path)
        else { throw Failure.invalidFile }
        try data.write(to: url, options: .atomic)
        return try await deliver(item)
    }

    private func deliver(_ item: DraftSubmission) async throws -> Bool {
        guard active.insert(item.id).inserted else { throw Failure.busy }
        defer { active.remove(item.id) }
        do {
            let service = try await CompanionEndpoint.connect(.drafts, directory: directory, session: session)
            guard try await service.stage(item) else { return false }
            try FileManager.default.removeItem(at: file(item.id))
            return true
        } catch {
            return false
        }
    }
}
